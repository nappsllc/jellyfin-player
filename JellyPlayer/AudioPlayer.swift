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

    /// Replaced with a fresh one if the system's media services restart (the old one is dead after that).
    private var player = AVPlayer()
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
    /// A reload of the current song that should start at this spot instead of the top, once the item is
    /// ready (used to recover a song that got stuck). `play` says whether to start playing there.
    private var pendingStart: (time: Double, play: Bool)?
    /// True between the start and end of an audio interruption (phone or FaceTime call, alarm, Siri, another app).
    private var interrupted = false
    /// Whether music was playing when the interruption began, so it only comes back if it was.
    private var resumeAfterInterruption = false
    /// Set after a call, a lost audio route or a media services restart. The next Play then checks that the
    /// song really starts, and reloads it at the same spot if it doesn't.
    private var sessionDisrupted = false
    private var stuckCheckTask: Task<Void, Never>?
    /// Checks once a second for AVPlayer refusing to start although the audio is already here (see `checkWaiting`).
    private var waitTimer: Timer?
    private var waitingSince: Date?
    /// Which song the download (`loader`) belongs to, so a reload of that song can keep what's downloaded.
    private var loaderSongId: String?
    /// True after Pause, false after Play: whether a song that broke mid-play should come back playing.
    private var pausedByUser = false
    /// Reloads of the current song after the player gave up on it (a stalled connection, CoreMedia -12889).
    /// Reset when a new song starts, or once a reload has played on for a while.
    private var recoveryAttempts = 0
    private var recoveredAt: Double?
    private var recoveryTask: Task<Void, Never>?
    private static let maxRecoveryAttempts = 8

    init(client: JellyfinClient) {
        self.client = client
        configureAudioSession()
        configureRemoteCommands()
        observePlayer()
        observeAudioSession()
        startWaitWatch()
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
        } else if let start = pendingStart {
            // The song is reloading at its old spot: flip whether it plays once it's there.
            if start.play { pause() } else { requestPlay() }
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
        pausedByUser = false
        if pendingStart != nil {
            // The song is being reloaded at its old spot: start once it's there, not from the top.
            pendingStart?.play = true
            return
        }
        if activateSession() {
            // Some calls never send "interruption ended"; being able to take the audio back means it's over.
            interrupted = false
        } else if interrupted {
            // Still on the call: play as soon as it ends.
            DiagLog.shared.add("  play pressed during an interruption: will play when it ends")
            resumeAfterInterruption = true
            return
        }
        if player.status == .failed {
            DiagLog.shared.add("  player had failed: making a new one")
            rebuildPlayer()
        }
        if player.currentItem == nil || player.currentItem?.status == .failed {
            reloadCurrent(play: true)
            return
        }
        if sessionDisrupted {
            // The download's connection usually died while the app slept through the call: start it again
            // from where it was (nothing downloaded is thrown away).
            loader?.restartDownload()
        }
        startPlayback()
        DiagLog.shared.add("  play\(artwork == nil ? " (no cover yet)" : " (cover set)")")
        isFirstTrack = false
        if sessionDisrupted { checkPlaybackStarts() }
    }

    func pause() {
        pausedByUser = true
        stuckCheckTask?.cancel()
        if pendingStart != nil { pendingStart?.play = false }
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
        if pendingStart != nil {
            // The song is still reloading: it will start at the new spot once it's ready.
            pendingStart?.time = target
            limitDownload()
            updateNowPlaying()
            return
        }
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
        stuckCheckTask?.cancel()
        recoveryTask?.cancel()
        pendingStart = nil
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

    /// Loads song `i`. With `startAt` above 0 it's a reload of the same song (to get it unstuck): it starts at
    /// that spot and keeps the same track id, so the lock screen and car don't see it as a new song.
    private func load(at i: Int, autoplay: Bool, transcoded: Bool = false, startAt: Double = 0) {
        guard queue.indices.contains(i) else { return }
        scan(0)
        stuckCheckTask?.cancel()
        recoveryTask?.cancel()
        let resuming = startAt > 0
        if !resuming { announceSerial &+= 1 }
        if !resuming || queue[i].id != current?.id {
            recoveryAttempts = 0
            recoveredAt = nil
        }
        if autoplay { pausedByUser = false }
        let localFile = transcoded ? nil : audioCache.localFile(for: queue[i].id)
        let url = localFile ?? (transcoded ? client.transcodedStreamURL(for: queue[i]) : client.directStreamURL(for: queue[i]))
        guard let url else { return }
        usingTranscode = transcoded
        index = i
        let song = queue[i]
        current = song
        elapsed = startAt
        seekTarget = resuming ? startAt : nil
        pendingStart = resuming ? (startAt, autoplay) : nil
        seekSerial += 1
        duration = song.duration ?? 0

        // A reload of the same streamed song keeps its download: everything already fetched stays, and the
        // new player item is fed from it (so a stall-recovery doesn't start the song's download over).
        let keepLoader = resuming && localFile == nil && !transcoded && loaderSongId == song.id
            && (loader?.isUsable ?? false)
        if !keepLoader {
            loader?.cancel()
            loader = nil
            loaderSongId = nil
        }
        playingLocalFile = localFile != nil
        if !keepLoader {
            loaded = playingLocalFile ? 1 : 0
            loadedParts = playingLocalFile ? [0..<1] : []
        }
        let asset: AVURLAsset
        if localFile != nil {
            asset = AVURLAsset(url: url)
        } else if keepLoader, let loader {
            DiagLog.shared.add("  reusing the download (\(Int(loader.progress * 100))% in)")
            loader.update(playhead: startAt, duration: duration, ahead: bufferAhead, stalled: false)
            loader.jumped(to: startAt)
            asset = loader.makeAsset()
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
            loaderSongId = songId
            newLoader.update(playhead: startAt, duration: duration, ahead: bufferAhead, stalled: false)
            if resuming { newLoader.jumped(to: startAt) }
            asset = newLoader.makeAsset()
        } else {
            asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": client.streamHeaders])
        }
        if !(resuming && recoveryAttempts > 8) { DiagLog.shared.add("SONG \(song.name) [\(song.id.prefix(8))] \(localFile != nil ? "saved file" : "from server")\(isFirstTrack ? ", first after launch" : "")") }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = bufferAhead ?? 0
        statusObservation = item.observe(\.status) { [weak self] item, _ in
            let status = item.status
            let error = item.error as NSError?
            let itemId = ObjectIdentifier(item)
            Task { @MainActor in
                // A late report from an item that has since been replaced (by a reload or the next song)
                // must not act on the new one.
                guard let self, self.player.currentItem.map(ObjectIdentifier.init) == itemId else { return }
                self.itemStatusChanged(status, error: error)
            }
        }
        // A player that is still "playing" starts a new item the moment it's ready. When the cover isn't
        // in hand yet, pause first, so the song only starts once the cover has been published.
        // A reload starts at its old spot, so it must not start playing from the top either.
        if resuming || (preparedArtwork[song.id] == nil &&
           ImageCache.shared.memoryImage(for: client.imageURLs(for: song, size: 600)) == nil) {
            player.pause()
        }
        player.replaceCurrentItem(with: item)

        // Get the cover first, then announce the track and start playing, so the car receives
        // the title and cover together (many head units read the cover only once per track).
        // A reload plays once it has reached its spot (see `itemStatusChanged`).
        loadArtwork(for: song, thenPlay: resuming ? false : autoplay)
    }

    private func itemStatusChanged(_ status: AVPlayerItem.Status, error: NSError?) {
        switch status {
        case .readyToPlay:
            consecutiveFailures = 0
            cacheCurrentAndNext()
            startAtPendingSpot()
        case .failed:
            lastFailure = error?.localizedDescription
            DiagLog.shared.add("  ITEM FAILED: \(Self.describe(error))")
            if Self.isConnectionProblem(error), recoverFromFailure(forever: true) { return }
            if !usingTranscode {
                // The original file isn't playable on iOS; ask the server to transcode it.
                load(at: index, autoplay: true, transcoded: true, startAt: pendingStart?.time ?? 0)
            } else {
                skipAfterFailure()
            }
        default:
            break
        }
    }

    /// A reloaded song is ready: jump to where it was, then play if that was asked for.
    private func startAtPendingSpot() {
        guard let start = pendingStart, let item = player.currentItem else { return }
        let time = CMTime(seconds: start.time, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item, let start = self.pendingStart else { return }
                self.pendingStart = nil
                self.seekTarget = nil
                let now = self.player.currentTime().seconds
                self.elapsed = now.isFinite ? now : start.time
                self.updateNowPlaying()
                DiagLog.shared.add("  reloaded song is back at \(Int(self.elapsed)) s\(start.play ? ", playing" : "")")
                if start.play { self.resume() }
            }
        }
    }

    /// Loads the current song again at the spot it was at. Used when it got stuck after a call or similar.
    private func reloadCurrent(play: Bool) {
        guard queue.indices.contains(index) else { return }
        let position = pendingStart?.time ?? seekTarget ?? elapsed
        DiagLog.shared.add("  reloading the song at \(Int(position)) s")
        pendingStart = nil
        // At least a hair past 0, so it's treated as a reload of the same song (same track id).
        load(at: index, autoplay: play, transcoded: usingTranscode, startAt: max(position, 0.01))
    }

    /// After a call, a lost audio route or a media services restart, a Play can leave the player stuck:
    /// it says it's playing but no sound comes and the position doesn't move. A streamed song is waiting on
    /// its download, which restarts itself when it goes quiet (see `DownloadingLoader`), so give that time.
    /// If it's still stuck after that, reload the song at the same spot.
    private func checkPlaybackStarts() {
        stuckCheckTask?.cancel()
        let item = player.currentItem
        let startedAt = elapsed
        let wait: UInt64 = loader != nil ? 12 : 3
        stuckCheckTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            guard !Task.isCancelled, let self, self.player.currentItem === item, self.pendingStart == nil else { return }
            // Paused again by the listener: nothing to fix (check again on the next Play).
            guard self.player.rate > 0 else { return }
            self.sessionDisrupted = false
            if self.player.timeControlStatus == .playing, self.elapsed > startedAt + 0.5 { return }
            if let loader = self.loader, self.player.currentItem?.status != .failed {
                // Reloading would throw away everything downloaded so far and start over (that's what made
                // it look like the download reset after a call). Just nudge the download again.
                DiagLog.shared.add("  still waiting after interruption (\(Self.describe(self.player.timeControlStatus))): restarting the download")
                loader.restartDownload()
                return
            }
            DiagLog.shared.add("  STUCK after interruption (\(Self.describe(self.player.timeControlStatus))): reloading")
            self.reloadCurrent(play: true)
        }
    }

    private nonisolated static func describe(_ status: AVPlayer.TimeControlStatus) -> String {
        switch status {
        case .paused: return "paused"
        case .waitingToPlayAtSpecifiedRate: return "waiting"
        case .playing: return "playing"
        @unknown default: return "unknown"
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

    /// The player gave up on the current song (a stalled or dropped connection, typically CoreMedia -12889,
    /// "no response for media file", after a jump or on a weak mobile signal). Reloads it at the same spot from
    /// the direct stream, keeping what was downloaded, after a short wait that grows with each try
    /// (0, 1, 2, 4, 8, 15 … s). Returns false once this song has used up its tries, or for a saved file.
    /// With `forever` (no signal, a dropped or stalled connection) it keeps trying every 5 s for as long as
    /// the song is loaded, so in the mountains playback carries on whenever there is signal again.
    private func recoverFromFailure(forever: Bool) -> Bool {
        guard queue.indices.contains(index), current != nil, !playingLocalFile else { return false }
        guard forever || recoveryAttempts < Self.maxRecoveryAttempts else {
            DiagLog.shared.add("  gave up recovering after \(recoveryAttempts) tries")
            return false
        }
        recoveryAttempts += 1
        stuckCheckTask?.cancel()
        recoveryTask?.cancel()
        let position = pendingStart?.time ?? seekTarget ?? elapsed
        let play = pendingStart?.play ?? !pausedByUser
        // Holds the position (in the app and on the lock screen) and the play/pause state during the wait;
        // Play, Pause and jumps made meanwhile update it.
        pendingStart = (position, play)
        seekTarget = position
        player.pause()
        recoveredAt = position
        let attempt = recoveryAttempts
        let delay: Double = attempt == 1 ? 0 : (forever ? 5 : min(pow(2, Double(attempt - 2)), 15))
        // Long stretches without signal would otherwise fill the log: after 8 tries, note every 12th (once a minute).
        if attempt <= 8 || attempt % 12 == 0 { DiagLog.shared.add("  RECOVERING at \(Int(position)) s (try \(attempt), in \(Int(delay)) s)") }
        let song = current?.id
        let doReload: @MainActor () -> Void = { [weak self] in
            guard let self, self.current?.id == song, let start = self.pendingStart else { return }
            self.pendingStart = nil
            // Always back to the direct stream: the server's transcoded (HLS) stream is the less reliable one.
            self.load(at: self.index, autoplay: start.play, transcoded: false, startAt: max(start.time, 0.01))
        }
        if delay == 0 {
            doReload()
        } else {
            updateNowPlaying()
            recoveryTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, self != nil else { return }
                doReload()
            }
        }
        return true
    }

    /// Network trouble rather than a file the phone can't play: worth trying the same stream again.
    private nonisolated static func isConnectionProblem(_ error: NSError?) -> Bool {
        var current = error
        while let e = current {
            if e.domain == NSURLErrorDomain { return !isServerRefusal(e) }
            // -12889 no response for media file, -12888 playlist unchanged / stalled, -12884 / -12886
            // timeouts, -15628 network read failure.
            if e.domain == "CoreMediaErrorDomain", [-12889, -12888, -12886, -12884, -15628].contains(e.code) {
                return true
            }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// The server answered, but with an error instead of the song (-1011, e.g. HTTP 404 or 500), or refused us.
    /// Asking again right away gets the same answer, so playback isn't held up retrying.
    private nonisolated static func isServerRefusal(_ error: NSError?) -> Bool {
        guard let error, error.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorBadServerResponse, NSURLErrorUserAuthenticationRequired,
                NSURLErrorNoPermissionsToReadFile, NSURLErrorFileDoesNotExist].contains(error.code)
    }

    private nonisolated static func describe(_ error: NSError?) -> String {
        guard let error else { return "no error given" }
        var text = "\(error.domain) \(error.code)"
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += " (\(underlying.domain) \(underlying.code))"
        }
        return text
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

    /// Watches the player's position and play state. Called again for a new player after a media services reset.
    private func attachPlayerObservers() {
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
    }

    private func detachPlayerObservers() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        rateObservation?.invalidate()
        rateObservation = nil
    }

    /// The system's media services restarted (rare, but it kills every player): start over with a new one.
    private func rebuildPlayer() {
        detachPlayerObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        player = AVPlayer()
        attachPlayerObservers()
    }

    private func observePlayer() {
        attachPlayerObservers()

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
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            MainActor.assumeIsolated {
                guard let self, item === self.player.currentItem else { return }
                self.lastFailure = error?.localizedDescription
                DiagLog.shared.add("  STOPPED MID-SONG: \(Self.describe(error))")
                // The song was playing, so the file itself is fine: the connection stalled (CoreMedia
                // -12889 "no response") or dropped. Pick it up again at the same spot instead of skipping.
                if !Self.isServerRefusal(error),
                   self.recoverFromFailure(forever: Self.isConnectionProblem(error)) { return }
                self.skipAfterFailure()
            }
        })
    }

    /// Calls, alarms and other apps taking the audio; headphones or the car disconnecting; media services restarting.
    private func observeAudioSession() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType)
            else { return }
            let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
            MainActor.assumeIsolated {
                switch type {
                case .began: self?.interruptionBegan()
                case .ended: self?.interruptionEnded(shouldResume: shouldResume)
                @unknown default: break
                }
            }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable
            else { return }
            MainActor.assumeIsolated { self?.audioDeviceLost() }
        })
        notificationTokens.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.mediaServicesWereReset() }
        })
    }

    private func interruptionBegan() {
        // A second "began" (it happens) must not forget that music was playing before the first.
        if !interrupted {
            resumeAfterInterruption = isPlaying || player.rate > 0 || pendingStart?.play == true
        }
        interrupted = true
        sessionDisrupted = true
        stuckCheckTask?.cancel()
        DiagLog.shared.add("INTERRUPTED (call, alarm or another app)\(resumeAfterInterruption ? " while playing" : "")")
        // The system has already silenced us; pause too, so the app, lock screen and car all show paused.
        if pendingStart != nil { pendingStart?.play = false }
        player.pause()
        isPlaying = false
        updateNowPlaying()
    }

    private func interruptionEnded(shouldResume: Bool) {
        let wasPlaying = resumeAfterInterruption
        interrupted = false
        resumeAfterInterruption = false
        DiagLog.shared.add("INTERRUPTION ENDED\(shouldResume ? ", may resume" : "")\(wasPlaying ? ", was playing" : "")")
        // Get the download going again now, so the next minute is there when Play is pressed.
        loader?.restartDownload()
        if shouldResume, wasPlaying {
            resume()
        } else {
            // Stay paused; Play (in the app, lock screen or car) takes the audio back and checks the song starts.
            updateNowPlaying()
        }
    }

    /// Headphones unplugged or the car's Bluetooth dropped. iOS pauses the player itself; keep everything in step.
    private func audioDeviceLost() {
        DiagLog.shared.add("AUDIO DEVICE GONE (headphones or car disconnected): paused")
        sessionDisrupted = true
        stuckCheckTask?.cancel()
        if pendingStart != nil { pendingStart?.play = false }
        player.pause()
        updateNowPlaying()
    }

    private func mediaServicesWereReset() {
        let wasPlaying = isPlaying || pendingStart?.play == true
        DiagLog.shared.add("MEDIA SERVICES RESET: new player\(wasPlaying ? ", resuming" : "")")
        interrupted = false
        resumeAfterInterruption = false
        sessionDisrupted = true
        configureAudioSession()
        rebuildPlayer()
        if current != nil { reloadCurrent(play: wasPlaying) }
    }

    /// Starts the player. If the audio at the playhead is already on the device, start at once.
    ///
    /// A plain `play()` lets AVPlayer decide whether the download is fast enough to "keep up" first. Our
    /// download deliberately stops once it's `bufferAhead` past the playhead, so when Play comes while it is
    /// idle (typically after a call, or after a pause) AVPlayer measures no incoming data, decides it would
    /// stall, and waits forever, showing "playing" with no sound. Jumping back fixed it because a seek makes
    /// AVPlayer start as soon as it has some data.
    private func startPlayback() {
        if audioOnHand(ahead: 5) {
            player.playImmediately(atRate: 1)
        } else {
            player.play()
        }
    }

    /// True if the next `ahead` seconds from the playhead are on the device (or the song is a saved file).
    private func audioOnHand(ahead: Double) -> Bool {
        guard player.currentItem?.status == .readyToPlay else { return false }
        if playingLocalFile { return true }
        guard let loader, duration > 0 else { return false }
        if loader.progress >= 1 { return true }
        let position = player.currentTime().seconds
        guard position.isFinite else { return false }
        let from = min(max(position / duration, 0), 1)
        let to = min((position + ahead) / duration, 1)
        // Parts are fractions of the file's bytes, which run a little ahead of time (tags and cover come first),
        // so this errs on the side of "not here yet", which just means the normal play().
        return loader.downloadedParts.contains { $0.lowerBound <= from && to <= $0.upperBound }
    }

    private func startWaitWatch() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkWaiting() }
        }
        RunLoop.main.add(timer, forMode: .common)
        waitTimer = timer
    }

    /// The same trap can close mid-song (AVPlayer re-checks after an interruption or a route change): if it
    /// has been waiting "to minimize stalls" for over a second while the audio is here, start it.
    private func checkWaiting() {
        guard player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
              player.reasonForWaitingToPlay == .toMinimizeStalls,
              pendingStart == nil, seekTarget == nil
        else {
            waitingSince = nil
            return
        }
        let since = waitingSince ?? Date()
        waitingSince = since
        guard Date().timeIntervalSince(since) >= 1, audioOnHand(ahead: 5) else { return }
        waitingSince = nil
        DiagLog.shared.add("  AVPlayer waiting to minimize stalls with the audio already here: starting it")
        player.playImmediately(atRate: 1)
    }

    private func tick(_ time: CMTime) {
        let seconds = time.seconds
        // While a jump is under way the position stays on where it's going.
        if seekTarget == nil, seconds.isFinite { elapsed = seconds }
        if let recoveredAt, seekTarget == nil, pendingStart == nil, elapsed > recoveredAt + 20 {
            // The reload has played on fine: a later stall gets a fresh set of tries.
            self.recoveredAt = nil
            recoveryAttempts = 0
        }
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

    /// Takes the audio back. Fails while a call still holds it.
    @discardableResult
    private func activateSession() -> Bool {
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            return true
        } catch {
            DiagLog.shared.add("  couldn't take the audio back: \(error.localizedDescription)")
            return false
        }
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
