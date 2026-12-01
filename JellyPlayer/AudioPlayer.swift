import AVFoundation
import MediaPlayer
import UIKit

/// Plays a queue of Jellyfin songs with AVPlayer, keeps playing in the background,
/// and drives the lock screen / Control Center controls.
@MainActor
final class AudioPlayer: ObservableObject {
    @Published private(set) var current: JFItem?
    @Published private(set) var isPlaying = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double = 0
    /// How much of the current song is on the device or buffered, from 0 to 1 (like YouTube's grey bar).
    @Published private(set) var loaded: Double = 0
    /// The downloaded parts of the current song as fractions of its length (after a jump there can be gaps).
    @Published private(set) var loadedParts: [Range<Double>] = []
    /// Set when playback fails, so the UI can show why.
    @Published var errorMessage: String?

    private(set) var shuffleEnabled = false
    private var queue: [JFItem] = []
    private var originalOrder: [JFItem] = []
    private var index = 0
    private var consecutiveFailures = 0
    private var lastFailure: String?
    private var usingTranscode = false
    private var playingLocalFile = false
    let audioCache = AudioCache()
    private var loader: DownloadingLoader?
    /// Save songs that were played in full on the device.
    var cacheAudio = true
    /// Download the next song in the queue ahead of time so it starts instantly (off by default).
    var prefetchNext = false
    /// How many seconds past the playhead a streamed song is downloaded. Nil downloads the whole song.
    var bufferAhead: Double? = 60 {
        didSet { limitDownload() }
    }

    private let player = AVPlayer()
    private let client: JellyfinClient
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var notificationTokens: [NSObjectProtocol] = []
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    /// Finished car/lock-screen artwork for the playing and next song, kept strongly by song id.
    /// The image memory cache is emptied when the app goes to the background (screen off), so relying on it
    /// meant the next cover often had to be fetched again over a sleepy connection, and missed the car.
    private var preparedArtwork: [String: MPMediaItemArtwork] = [:]
    /// True while a new track waits (up to 3 s) for its cover before starting. A Play press from the car
    /// during that time is held until the cover is in, so the car never sees the track start without it.
    private var waitingForCover = false
    private var playRequestedWhileWaiting = false
    /// A Play press (usually the car waking the app) that came before any song was loaded.
    /// It is remembered and honoured when the first song loads, after its cover is in.
    private(set) var playRequestedEarly = false
    /// The first track after the app starts. A car that woke the app with its Play button may have asked
    /// for the track before the app had one, so the first track is announced a second time shortly after.
    private var isFirstTrack = true
    private var scanTimer: Timer?
    /// Changes every time a track is announced afresh. Sent as the track's id, so a re-announce looks
    /// like a different track to the system and the car asks for the title and cover again.
    private var announceSerial: UInt64 = UInt64(Date().timeIntervalSince1970)
    /// Where the latest jump is going, until the player has got there. The position shown stays on it
    /// (in the app and on the lock screen) while the new spot downloads.
    private var seekTarget: Double?
    private var seekSerial = 0
    /// Background time while a jump made with playback paused (e.g. from the lock screen) downloads.
    private var seekBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var lastLoggedAnnouncement = ""

    init(client: JellyfinClient) {
        self.client = client
        configureAudioSession()
        configureRemoteCommands()
        observePlayer()
    }

    // MARK: Public controls

    /// Start playing `songs`. With shuffle on the order is randomized (the tapped song still plays first).
    /// Swaps the list being played without interrupting the current song (it must be in `songs`).
    func replaceQueue(with songs: [JFItem]) {
        guard let current, songs.contains(current) else { return }
        originalOrder = songs
        if shuffleEnabled {
            queue = [current] + songs.filter { $0 != current }.shuffled()
            index = 0
        } else {
            queue = songs
            index = songs.firstIndex(of: current) ?? 0
        }
    }

    func play(songs: [JFItem], startAt song: JFItem? = nil, autoplay: Bool = true) {
        guard !songs.isEmpty else { return }
        originalOrder = songs
        if shuffleEnabled {
            var shuffled = songs.shuffled()
            if let song, let i = shuffled.firstIndex(of: song) { shuffled.swapAt(0, i) }
            queue = shuffled
            index = 0
        } else {
            queue = songs
            index = song.flatMap { songs.firstIndex(of: $0) } ?? 0
        }
        consecutiveFailures = 0
        let early = playRequestedEarly
        playRequestedEarly = false
        load(at: index, autoplay: autoplay || early)
    }

    func setShuffle(_ on: Bool) {
        guard on != shuffleEnabled else { return }
        shuffleEnabled = on
        guard let current else { return }
        if on {
            queue = [current] + originalOrder.filter { $0 != current }.shuffled()
            index = 0
        } else {
            queue = originalOrder
            index = originalOrder.firstIndex(of: current) ?? 0
        }
    }

    func togglePlayPause() {
        if player.currentItem == nil {
            guard !queue.isEmpty else {
                DiagLog.shared.add("  play pressed before any song was loaded: remembered")
                playRequestedEarly = true
                return
            }
            load(at: index, autoplay: true)
        } else if player.timeControlStatus == .paused {
            requestPlay()
        } else {
            pause()
        }
    }

    /// Play from a button (in the app, lock screen or car). Waits for the cover if a new track is still getting it.
    func requestPlay() {
        guard player.currentItem != nil else {
            // Nothing is loaded yet (the car's Play button just woke the app). Telling the player to play
            // now would make the first song start the instant it loads, before its cover is published.
            if queue.isEmpty {
                DiagLog.shared.add("  play pressed before any song was loaded: remembered")
                playRequestedEarly = true
            } else {
                load(at: index, autoplay: true)
            }
            return
        }
        if waitingForCover { playRequestedWhileWaiting = true } else { resume() }
    }

    func resume() {
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play()
        DiagLog.shared.add("  play\(artwork == nil ? " (no cover yet)" : " (cover set)")")
        isFirstTrack = false
    }

    func pause() {
        player.pause()
    }

    func next() {
        guard !queue.isEmpty else { return }
        var n = index + 1
        if n >= queue.count {
            // Loop the folder forever, reshuffling each pass.
            if shuffleEnabled { queue.shuffle() }
            n = 0
        }
        load(at: n, autoplay: true)
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if elapsed > 3 {
            seek(to: 0)
        } else {
            load(at: index > 0 ? index - 1 : queue.count - 1, autoplay: true)
        }
    }

    /// Jumps to `seconds`. A part that's already downloaded plays at once; otherwise the position stays on the
    /// new spot while it downloads (that spot first, then the gap behind it, see `DownloadingLoader`).
    func seek(to seconds: Double) {
        guard player.currentItem != nil else { return }
        var target = max(seconds, 0)
        if duration > 0 { target = min(target, duration) }
        seekSerial += 1
        let serial = seekSerial
        seekTarget = target
        elapsed = target
        loader?.jumped(to: target)
        limitDownload()
        holdBackgroundTimeWhilePaused()
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] finished in
            Task { @MainActor in
                guard let self, serial == self.seekSerial else { return }
                self.seekTarget = nil
                if finished {
                    let now = self.player.currentTime().seconds
                    if now.isFinite { self.elapsed = now }
                }
                self.updateNowPlaying()
            }
        }
        updateNowPlaying()
    }

    /// With playback paused iOS may suspend the app (screen locked), which would stop the download for a
    /// jump made from the lock screen. Keep it running for up to 30 s.
    private func holdBackgroundTimeWhilePaused() {
        guard player.timeControlStatus == .paused else { return }
        if seekBackgroundTask != .invalid { UIApplication.shared.endBackgroundTask(seekBackgroundTask) }
        let id = UIApplication.shared.beginBackgroundTask(withName: "seek") { [weak self] in
            MainActor.assumeIsolated { self?.endSeekBackgroundTask() }
        }
        seekBackgroundTask = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.seekBackgroundTask == id else { return }
                self.endSeekBackgroundTask()
            }
        }
    }

    private func endSeekBackgroundTask() {
        guard seekBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(seekBackgroundTask)
        seekBackgroundTask = .invalid
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        queue = []
        originalOrder = []
        current = nil
        elapsed = 0
        duration = 0
        artwork = nil
        preparedArtwork = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: Loading

    private func load(at i: Int, autoplay: Bool, transcoded: Bool = false) {
        guard queue.indices.contains(i) else { return }
        scan(0)
        announceSerial &+= 1
        let localFile = transcoded ? nil : audioCache.localFile(for: queue[i].id)
        let url = localFile ?? (transcoded ? client.transcodedStreamURL(for: queue[i]) : client.directStreamURL(for: queue[i]))
        guard let url else { return }
        usingTranscode = transcoded
        index = i
        let song = queue[i]
        current = song
        elapsed = 0
        seekTarget = nil
        seekSerial += 1
        duration = song.duration ?? 0

        loader?.cancel()
        loader = nil
        playingLocalFile = localFile != nil
        loaded = playingLocalFile ? 1 : 0
        loadedParts = playingLocalFile ? [0..<1] : []
        let asset: AVURLAsset
        if localFile != nil {
            asset = AVURLAsset(url: url)
        } else if !transcoded {
            // Download the file once and play it as it arrives, only `bufferAhead` seconds past the playhead.
            // A song played to the end has been downloaded whole and is saved to the device if that's on.
            let songId = song.id
            let cache = audioCache
            let newLoader = DownloadingLoader(remoteURL: url, headers: client.streamHeaders) { [weak self] data, mimeType in
                Task { @MainActor [weak self] in
                    guard self?.cacheAudio ?? false else { return }
                    cache.save(data, songId: songId, mimeType: mimeType)
                }
            }
            loader = newLoader
            newLoader.update(playhead: 0, duration: duration, ahead: bufferAhead, stalled: false)
            asset = newLoader.makeAsset()
        } else {
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": client.streamHeaders])
        }
        DiagLog.shared.add("SONG \(song.name) [\(song.id.prefix(8))] \(localFile != nil ? "saved file" : "from server")\(isFirstTrack ? ", first after launch" : "")")
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = bufferAhead ?? 0
        statusObservation = item.observe(\.status) { [weak self] item, _ in
            let status = item.status
            let error = item.error?.localizedDescription
            Task { @MainActor in self?.itemStatusChanged(status, error: error) }
        }
        // A player that is still "playing" starts a new item the moment it's ready. When the cover isn't
        // in hand yet, pause first, so the song only starts once the cover has been published.
        if preparedArtwork[song.id] == nil,
           ImageCache.shared.memoryImage(for: client.imageURLs(for: song, size: 600)) == nil {
            player.pause()
        }
        player.replaceCurrentItem(with: item)

        // Get the cover first, then announce the track and start playing, so the car receives
        // the title and cover together (many head units read the cover only once per track).
        loadArtwork(for: song, thenPlay: autoplay)
    }

    private func itemStatusChanged(_ status: AVPlayerItem.Status, error: String?) {
        switch status {
        case .readyToPlay:
            consecutiveFailures = 0
            cacheCurrentAndNext()
        case .failed:
            lastFailure = error
            if !usingTranscode {
                // The original file isn't playable on iOS; ask the server to transcode it.
                load(at: index, autoplay: true, transcoded: true)
            } else {
                skipAfterFailure()
            }
        default:
            break
        }
    }

    /// Pre-loads the next song in the queue so it starts instantly. (The playing song saves itself as it downloads.)
    private func cacheCurrentAndNext() {
        guard queue.count > 1 else { return }
        let nextSong = queue[(index + 1) % queue.count]
        // Pre-load the next cover so it's ready the instant the track changes (for car stereos).
        let nextCover = client.imageURLs(for: nextSong, size: 600)
        let nextFallback = client.imageURLs(for: nextSong, size: 150)
        if preparedArtwork[nextSong.id] == nil {
            Task { [weak self] in
                var image = await ImageCache.shared.image(for: nextCover)
                if image == nil { image = await ImageCache.shared.image(for: nextFallback) }
                guard let image, let self else { return }
                let art = await Task.detached { Self.makeArtwork(image) }.value
                self.preparedArtwork[nextSong.id] = art
            }
        }
        guard prefetchNext, cacheAudio else { return }
        guard let url = client.directStreamURL(for: nextSong) else { return }
        audioCache.store(songId: nextSong.id, from: url, headers: client.streamHeaders)
    }

    private func skipAfterFailure() {
        consecutiveFailures += 1
        // Stop after 3 failures in a row (e.g. server unreachable or stream rejected) and say why.
        guard consecutiveFailures < min(3, queue.count) else {
            player.pause()
            errorMessage = "Couldn't play songs from the server: \(lastFailure ?? "unknown error")"
            return
        }
        next()
    }

    private func loadArtwork(for song: JFItem, thenPlay: Bool) {
        artworkTask?.cancel()
        // A Play press held for the previous track's cover carries over to this one.
        let heldPlay = waitingForCover && playRequestedWhileWaiting
        let shouldPlay = thenPlay || heldPlay
        waitingForCover = false
        playRequestedWhileWaiting = false
        // Only the playing song's and the next song's artwork need to stay around.
        preparedArtwork = preparedArtwork.filter { $0.key == song.id || $0.key == nextSongId }
        let urls = client.imageURLs(for: song, size: 600)
        // Smaller list thumbnails are often already on disk, which helps when offline.
        let fallbackURLs = client.imageURLs(for: song, size: 150)
        // The next song's cover is pre-loaded, so it's usually ready right away.
        if let prepared = preparedArtwork[song.id] {
            DiagLog.shared.add("  cover: ready in advance")
            artwork = prepared
            updateNowPlaying()
            if shouldPlay { resume() }
            return
        }
        if let cached = ImageCache.shared.memoryImage(for: urls) {
            DiagLog.shared.add("  cover: in memory")
            artwork = Self.makeArtwork(cached)
            preparedArtwork[song.id] = artwork
            updateNowPlaying()
            if shouldPlay { resume() }
            return
        }
        artwork = nil
        waitingForCover = true
        playRequestedWhileWaiting = false
        DiagLog.shared.add("  cover: not ready, loading (disk, then server)")
        let waitStarted = Date()
        // Between songs nothing is playing, so with the screen off iOS could suspend the app mid-download.
        // Ask for a little background time until the cover is in.
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "cover")
        artworkTask = Task { [weak self] in
            defer { if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) } }
            // One download, shared by the 3 s wait and the rest: a slow connection (common with the
            // screen off) no longer gets cut off at 3 s and pushed back to a retry 10 s later.
            let fetch = Task.detached { () -> UIImage? in
                if let image = await ImageCache.shared.image(for: urls) { return image }
                return await ImageCache.shared.image(for: fallbackURLs)
            }
            let first = await Self.waitForCover(fetch, timeout: 3)
            guard !Task.isCancelled, let self, self.current?.id == song.id else { return }
            let play = shouldPlay || self.playRequestedWhileWaiting
            self.waitingForCover = false
            self.playRequestedWhileWaiting = false
            let waited = String(format: "%.1f", Date().timeIntervalSince(waitStarted))
            DiagLog.shared.add("  cover: \(first == nil ? "NOT loaded" : "loaded") after \(waited) s wait")
            if let first { self.setArtwork(first, for: song) }
            self.updateNowPlaying()
            if play {
                // On the very first song the system starts telling the car about this app the moment
                // playback begins. Give it a moment to take in the cover first, or the car can get the
                // title without it.
                if self.isFirstTrack, first != nil {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    guard !Task.isCancelled, self.current?.id == song.id else { return }
                }
                self.resume()
            }
            guard first == nil else { return }

            // Not there within 3 s: keep waiting for the same download, then show it as soon as it lands.
            var image = await fetch.value
            // If the connection is down, keep retrying (10 s, 20 s, 40 s … up to 2 min apart) while this song plays.
            // Quick at first (2, 4, 8 s …), because right after launch the network is often just not up yet.
            var delay: UInt64 = 2
            while image == nil, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(delay * 2, 120)
                // A "no image" answer may have been the server still preparing it; ask again.
                ImageCache.shared.forgetMissing(urls + fallbackURLs)
                image = await ImageCache.shared.image(for: urls)
                if image == nil { image = await ImageCache.shared.image(for: fallbackURLs) }
            }
            guard let image, !Task.isCancelled, self.current?.id == song.id else { return }
            DiagLog.shared.add("  cover: loaded late, announcing the song again")
            self.setArtwork(image, for: song)
            self.reannounce()
        }
    }

    /// A cover that arrived after the track was already announced: publish it under a new track id, so the
    /// system passes it on as a change. The info is never cleared first: on a Tesla, clearing it made the
    /// car drop the cover it had and not ask again.
    private func reannounce() {
        announceSerial &+= 1
        DiagLog.shared.add("  late cover: published under a new track id")
        updateNowPlaying()
    }

    private var nextSongId: String? {
        guard queue.count > 1 else { return nil }
        return queue[(index + 1) % queue.count].id
    }

    private func setArtwork(_ image: UIImage, for song: JFItem) {
        let art = Self.makeArtwork(image)
        artwork = art
        preparedArtwork[song.id] = art
    }

    /// The download's result, or nil if it isn't done within `timeout` seconds (the download keeps going).
    private nonisolated static func waitForCover(_ fetch: Task<UIImage?, Never>, timeout: Double) async -> UIImage? {
        await withTaskGroup(of: UIImage?.self) { group in
            group.addTask { await fetch.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    /// Lock screen / CarPlay / Bluetooth artwork: the cover centre-cropped to a 600 px square, drawn once.
    /// The system calls the handler on a background thread, so it only hands back the finished image
    /// (as the first builds did, when car covers worked) and isn't tied to the main actor.
    private nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        let square = squareImage(image, side: 600)
        return MPMediaItemArtwork(boundsSize: square.size) { size in
            DiagLog.shared.add("  system asked for the cover at \(Int(size.width))x\(Int(size.height))")
            return square
        }
    }

    private nonisolated static func squareImage(_ image: UIImage, side: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let size = image.size
            let scale = max(side / max(size.width, 1), side / max(size.height, 1))
            let drawn = CGSize(width: size.width * scale, height: size.height * scale)
            UIColor.black.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: side, height: side))
            image.draw(in: CGRect(x: (side - drawn.width) / 2, y: (side - drawn.height) / 2,
                                  width: drawn.width, height: drawn.height))
        }
    }

    // MARK: Observation

    private func observePlayer() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { _ = self?.tick(time) }
        }

        rateObservation = player.observe(\.timeControlStatus) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            Task { @MainActor in
                guard let self else { return }
                self.limitDownload()
                self.isPlaying = playing
                // Also when it goes from waiting for data to actually playing, so the lock screen's
                // position only moves while sound is coming out.
                self.updateNowPlaying()
            }
        }

        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, item === self.player.currentItem else { return }
                self.next()
            }
        })
        notificationTokens.append(center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            let error = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated {
                guard let self, item === self.player.currentItem else { return }
                self.lastFailure = error
                self.skipAfterFailure()
            }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: rawType) == .ended,
                  let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt,
                  AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
            else { return }
            DiagLog.shared.add("BUTTON play (car / lock screen / headphones)")
            MainActor.assumeIsolated { _ = self?.requestPlay() }
        })
    }

    private func tick(_ time: CMTime) {
        let seconds = time.seconds
        // While a jump is under way the position stays on where it's going.
        if seekTarget == nil, seconds.isFinite { elapsed = seconds }
        limitDownload()
        updateLoaded()
        if let itemDuration = player.currentItem?.duration.seconds,
           itemDuration.isFinite, itemDuration > 0, abs(itemDuration - duration) > 0.5 {
            duration = itemDuration
            updateNowPlaying()
        }
    }

    /// Lets the playing song's download run `bufferAhead` seconds past the playhead. While playback is
    /// stuck waiting for data, whatever the player needs is fetched even past that, so it never stalls.
    private func limitDownload() {
        let stalled = player.timeControlStatus == .waitingToPlayAtSpecifiedRate && seekTarget == nil
        loader?.update(playhead: elapsed, duration: duration, ahead: bufferAhead, stalled: stalled)
    }

    private func updateLoaded() {
        let value: Double
        let parts: [Range<Double>]
        if playingLocalFile {
            value = 1
            parts = [0..<1]
        } else if let loader {
            value = loader.progress
            parts = loader.downloadedParts
        } else if let item = player.currentItem, duration > 0 {
            // Streaming without saving: use what AVPlayer has buffered.
            parts = item.loadedTimeRanges.compactMap { value -> Range<Double>? in
                let range = value.timeRangeValue
                let lower = min(1, max(0, range.start.seconds / duration))
                let upper = min(1, max(0, CMTimeRangeGetEnd(range).seconds / duration))
                return lower.isFinite && upper.isFinite && upper > lower ? lower..<upper : nil
            }
            value = parts.map { $0.upperBound }.max() ?? 0
        } else {
            value = 0
            parts = []
        }
        if abs(value - loaded) > 0.002 { loaded = value }
        if parts != loadedParts { loadedParts = parts }
    }

    // MARK: System integration

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    private func configureRemoteCommands() {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.requestPlay() }
            return .success
        }
        commands.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.pause() }
            return .success
        }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.togglePlayPause() }
            return .success
        }
        commands.nextTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.next() }
            return .success
        }
        commands.previousTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.previous() }
            return .success
        }
        // Holding next / previous on a car stereo or headphones sends fast-forward / rewind over Bluetooth
        // (Bluetooth has no "jump to this position"), so scan through the song while the button is held.
        commands.seekForwardCommand.addTarget { [weak self] event in
            guard let event = event as? MPSeekCommandEvent else { return .commandFailed }
            let begin = event.type == .beginSeeking
            MainActor.assumeIsolated { _ = self?.scan(begin ? 1 : 0) }
            return .success
        }
        commands.seekBackwardCommand.addTarget { [weak self] event in
            guard let event = event as? MPSeekCommandEvent else { return .commandFailed }
            let begin = event.type == .beginSeeking
            MainActor.assumeIsolated { _ = self?.scan(begin ? -1 : 0) }
            return .success
        }
        // The lock screen / Control Center scrubber.
        commands.changePlaybackPositionCommand.isEnabled = true
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            MainActor.assumeIsolated { _ = self?.seek(to: position) }
            return .success
        }
    }

    /// Scans through the song while a fast-forward (1) or rewind (-1) button is held; 0 stops.
    /// Moves 5 s of music every 0.4 s, and never past the ends (so it can't skip to another song).
    private func scan(_ direction: Double) {
        scanTimer?.invalidate()
        scanTimer = nil
        guard direction != 0, current != nil else { return }
        let step: () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.duration > 0 else { return }
                let target = min(max(self.elapsed + direction * 5, 0), max(self.duration - 2, 0))
                self.seek(to: target)
            }
        }
        step()
        let timer = Timer(timeInterval: 0.4, repeats: true) { _ in step() }
        RunLoop.main.add(timer, forMode: .common)
        scanTimer = timer
        // Safety net: a car that never sends "released" must not scan forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self, weak timer] in
            guard let timer, timer.isValid else { return }
            MainActor.assumeIsolated { if self?.scanTimer === timer { self?.scan(0) } else { timer.invalidate() } }
        }
    }

    private func updateNowPlaying() {
        guard let current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: current.name,
            MPMediaItemPropertyArtist: current.artistLine,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            // Only 1 while sound is actually coming out: while a jump downloads, the lock screen's position
            // stays on the new spot instead of running ahead on its own.
            MPNowPlayingInfoPropertyPlaybackRate: player.timeControlStatus == .playing && seekTarget == nil ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if let album = current.album { info[MPMediaItemPropertyAlbumTitle] = album }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        info[MPMediaItemPropertyPersistentID] = NSNumber(value: announceSerial)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        let announcement = "\(current.id)|\(announceSerial)|\(artwork != nil)"
        if announcement != lastLoggedAnnouncement {
            lastLoggedAnnouncement = announcement
            DiagLog.shared.add("  announced \(artwork != nil ? "WITH" : "WITHOUT") cover")
        }
    }
}
