import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Byte ranges of a file that are already downloaded: sorted, never overlapping or touching.
struct ByteRanges {
    private(set) var ranges: [Range<Int64>] = []

    var byteCount: Int64 { ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }

    mutating func insert(_ new: Range<Int64>) {
        guard !new.isEmpty else { return }
        var lower = new.lowerBound
        var upper = new.upperBound
        var result: [Range<Int64>] = []
        result.reserveCapacity(ranges.count + 1)
        var placed = false
        for range in ranges {
            if range.upperBound < lower {
                result.append(range)
            } else if range.lowerBound > upper {
                if !placed { result.append(lower..<upper); placed = true }
                result.append(range)
            } else {
                lower = min(lower, range.lowerBound)
                upper = max(upper, range.upperBound)
            }
        }
        if !placed { result.append(lower..<upper) }
        ranges = result
    }

    /// The end of the downloaded range that holds `offset`, or nil if that byte isn't downloaded.
    func end(containing offset: Int64) -> Int64? {
        ranges.first { $0.contains(offset) }?.upperBound
    }

    /// The first byte in `span` that isn't downloaded yet.
    func firstMissing(in span: Range<Int64>) -> Int64? {
        var position = span.lowerBound
        for range in ranges {
            if range.upperBound <= position { continue }
            if range.lowerBound > position { break }
            position = range.upperBound
        }
        return position < span.upperBound ? position : nil
    }

    /// Where the next downloaded range after `offset` starts (the end of the gap at `offset`).
    func nextStart(after offset: Int64) -> Int64? {
        ranges.first { $0.lowerBound > offset }?.lowerBound
    }

    func covers(_ span: Range<Int64>) -> Bool { firstMissing(in: span) == nil }
}

/// Downloads a song in pieces and feeds AVPlayer from the downloaded bytes as they arrive, so playback starts
/// right away without a second, separate stream. When every piece is in, the file is handed to the cache.
///
/// What gets downloaded, in order of priority:
/// 1. whatever the player is waiting for right now (for example the spot the listener just jumped to),
/// 2. up to `ahead` seconds past the playhead,
/// 3. the gap behind the playhead that a jump forward skipped over.
/// Jumps into parts that are already downloaded are answered from memory at once.
final class DownloadingLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private static let scheme = "jellyplayer-cache"

    private let remoteURL: URL
    private let headers: [String: String]
    private let onComplete: @Sendable (Data, String) -> Void
    private let queue = DispatchQueue(label: "pw.napps.JellyPlayer.loader")

    // Only touched on `queue`.
    private var session: URLSession?
    private var task: URLSessionDataTask?
    /// Where the running download writes its next byte, and where its range ends.
    private var cursor: Int64 = 0
    private var taskEnd: Int64 = .max
    private var haveResponse = false
    private var data = Data()
    private var have = ByteRanges()
    private var finished = false
    private var cancelled = false
    private var totalLength: Int64 = -1
    private var mimeType = ""
    private var retries = 0
    private var retryScheduled = false
    /// When the running download last got anything from the server. A download that goes quiet while the
    /// player waits (common after a phone call: the connection dies while the app is asleep, but the request
    /// never reports an error) is started again from the same byte.
    private var lastDataAt = Date()
    private static let silentDownloadLimit: TimeInterval = 8
    private var pending: [AVAssetResourceLoadingRequest] = []
    /// The server ignored a range, so the file can only be fetched in one go from the start.
    private var rangesUnsupported = false

    // Where playback is, from `update`.
    private var playhead: Double = 0
    private var songDuration: Double = 0
    private var ahead: Double? = 60
    private var stalled = false
    /// While stalled, reads past the window may be fetched up to here. Grows by 10 s of audio at most every
    /// 4 s of stall, so a stall can never turn into downloading the rest of the song.
    private var stallAllowance: Int64 = 0
    private var stallStepAt: Date?
    /// A known point in the file: byte `anchorByte` plays at `anchorTime` seconds. It starts at the top of the
    /// file and moves to where the player started reading after a jump, so the playhead's byte offset isn't
    /// thrown off by a large embedded cover or a variable bit rate.
    private var anchorByte: Int64 = 0
    private var anchorTime: Double = 0
    /// Set by a jump until the player's first read for the new spot arrives (or 2 s pass).
    private var jumpAnchor: (time: Double, at: Date)?

    /// Effectively unlimited: keep trying for as long as this song is loaded.
    private static func retryDelay(_ attempt: Int) -> Double { min(pow(2, Double(attempt - 1)), 15) }

    private let progressLock = NSLock()
    private var downloadedFraction: Double = 0
    private var downloadedSpans: [Range<Double>] = []

    /// How much of the song has been downloaded, from 0 to 1. Safe to read from any thread.
    var progress: Double {
        progressLock.lock(); defer { progressLock.unlock() }
        return downloadedFraction
    }

    /// The downloaded parts of the song as fractions of the file, for the progress bar. Safe from any thread.
    var downloadedParts: [Range<Double>] {
        progressLock.lock(); defer { progressLock.unlock() }
        return downloadedSpans
    }

    private func publishProgress() {
        let total = totalLength > 0 ? Double(totalLength) : 0
        var spans: [Range<Double>] = []
        var fraction: Double = 0
        if finished {
            spans = [0..<1]; fraction = 1
        } else if total > 0 {
            fraction = min(1, Double(have.byteCount) / total)
            for range in have.ranges {
                let lower = Double(range.lowerBound) / total
                let upper = min(1, Double(range.upperBound) / total)
                // Join slivers so the bar doesn't flicker with hairline gaps.
                if let last = spans.last, lower - last.upperBound < 0.003 {
                    spans[spans.count - 1] = last.lowerBound..<max(last.upperBound, upper)
                } else if upper > lower {
                    spans.append(lower..<upper)
                }
            }
        }
        progressLock.lock(); downloadedFraction = fraction; downloadedSpans = spans; progressLock.unlock()
    }

    init(remoteURL: URL, headers: [String: String], onComplete: @escaping @Sendable (Data, String) -> Void) {
        self.remoteURL = remoteURL
        self.headers = headers
        self.onComplete = onComplete
        super.init()
    }

    /// False once the server refused the song outright: a reload then needs a new loader.
    var isUsable: Bool {
        progressLock.lock(); defer { progressLock.unlock() }
        return !gaveUp
    }
    private var gaveUp = false

    /// An asset whose bytes come from this loader. Called again to reload the same song after the player gave
    /// up on it (a stalled connection): the new asset is fed from everything downloaded so far, and reads
    /// still waiting from the old one are dropped.
    func makeAsset() -> AVURLAsset {
        queue.async { [self] in pending.removeAll() }
        var components = URLComponents(url: remoteURL, resolvingAgainstBaseURL: false)!
        components.scheme = Self.scheme
        let asset = AVURLAsset(url: components.url!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    /// Where playback is. The download stays at most `ahead` seconds past `playhead` (nil: the whole song).
    /// While `stalled`, whatever the player is waiting for is fetched even past that window.
    func update(playhead: Double, duration: Double, ahead: Double?, stalled: Bool) {
        queue.async { [self] in
            self.playhead = max(0, playhead)
            if duration > 0 { songDuration = duration }
            self.ahead = ahead
            self.stalled = stalled
            updateStallAllowance()
            replan()
            if stalled, task != nil, Date().timeIntervalSince(lastDataAt) > Self.silentDownloadLimit {
                DiagLog.shared.add("  download silent for \(Int(Self.silentDownloadLimit)) s while waiting: starting it again")
                restartNow()
            }
        }
    }

    /// The connection may have died while the app was asleep (a phone call, a lost route): drop it and carry
    /// on from the same byte with a fresh connection. What is already downloaded is kept.
    func restartDownload() {
        queue.async { [self] in restartNow() }
    }

    private func restartNow() {
        guard !cancelled, !finished else { return }
        let running = task
        task = nil
        running?.cancel()
        // Its connections may be dead too; the next download makes a new session.
        session?.invalidateAndCancel()
        session = nil
        retries = 0
        retryScheduled = false
        lastDataAt = Date()
        replan()
    }

    /// The listener jumped to `seconds`. The player's next read tells us where that is in the file.
    func jumped(to seconds: Double) {
        queue.async { [self] in
            playhead = max(0, seconds)
            jumpAnchor = (playhead, Date())
            replan()
            // If the player had the new spot buffered already it may not read at all: plan without it then.
            queue.asyncAfter(deadline: .now() + 2.1) { [self] in replan() }
        }
    }

    func cancel() {
        queue.async { [self] in
            cancelled = true
            let running = task
            task = nil
            running?.cancel()
            session?.invalidateAndCancel()
            session = nil
            pending.removeAll()
        }
    }

    // MARK: Planning

    private var bytesPerSecond: Double {
        guard totalLength > 0, songDuration > 0 else { return 0 }
        return Double(totalLength) / songDuration
    }

    private var playheadByte: Int64 {
        let rate = bytesPerSecond
        guard rate > 0 else { return 0 }
        let byte = Double(anchorByte) + (playhead - anchorTime) * rate
        return min(max(Int64(byte), 0), totalLength)
    }

    /// The end of the stretch to keep downloaded ahead of the playhead.
    private var windowEnd: Int64 {
        guard let ahead, !rangesUnsupported, bytesPerSecond > 0 else { return totalLength }
        // At least 1 MB, so a large embedded cover at the start of the file never starves playback.
        return min(max(playheadByte + Int64(ahead * bytesPerSecond), 1_000_000), totalLength)
    }

    /// Bytes the window has to grow by before an idle download starts again (avoids lots of tiny requests).
    private var resumeMargin: Int64 {
        guard let ahead, bytesPerSecond > 0 else { return 0 }
        return Int64(min(ahead / 4, 15) * bytesPerSecond)
    }

    private var waitingForJumpAnchor: Bool {
        guard let jumpAnchor else { return false }
        return Date().timeIntervalSince(jumpAnchor.at) < 2
    }

    /// While playback is stuck waiting, let reads past the window through, 10 s of audio at a time.
    /// (This used to move the window to wherever the player was reading, and as the player reads everything
    /// it is given, the window ran ahead with the download: a stall could pull in the whole song.)
    private func updateStallAllowance() {
        guard stalled, bytesPerSecond > 0 else {
            stallStepAt = nil
            stallAllowance = 0
            return
        }
        if let stepAt = stallStepAt, Date().timeIntervalSince(stepAt) < 4 { return }
        stallStepAt = Date()
        let length = totalLength
        let reading = pending.compactMap { request -> Int64? in
            guard let dataRequest = request.dataRequest else { return nil }
            let end = dataRequest.requestsAllDataToEndOfResource ? length
                : min(length, dataRequest.requestedOffset + Int64(dataRequest.requestedLength))
            guard dataRequest.currentOffset < end else { return nil }
            return have.firstMissing(in: dataRequest.currentOffset..<end)
        }.min() ?? windowEnd
        stallAllowance = max(stallAllowance, windowEnd, reading) + Int64(10 * bytesPerSecond)
    }

    /// True for a read that starts on its own, away from what is downloaded (the player jumping somewhere, or
    /// looking at an index at the end of the file), as opposed to playback simply reading on.
    private func isFreshRead(_ dataRequest: AVAssetResourceLoadingDataRequest) -> Bool {
        let start = dataRequest.requestedOffset
        return dataRequest.currentOffset == start && start > 0 && have.end(containing: start - 1) == nil
    }

    /// The byte the download should continue from, or nil if nothing needs downloading now.
    private func nextTarget() -> Int64? {
        guard haveResponse else { return 0 }
        guard totalLength > 0 else {
            // Size unknown: the server sends the file in one go, so just let it run.
            return finished ? nil : cursor
        }
        let length = totalLength
        if rangesUnsupported { return have.firstMissing(in: 0..<length) }
        let windowEnd = self.windowEnd
        let playheadByte = self.playheadByte

        // 1. Whatever the player is waiting for, up to the window.
        var wanted: Int64?
        for request in pending {
            guard let dataRequest = request.dataRequest else { continue }
            let toEnd = dataRequest.requestsAllDataToEndOfResource
            let end = toEnd ? length : min(length, dataRequest.requestedOffset + Int64(dataRequest.requestedLength))
            guard dataRequest.currentOffset < end,
                  let missing = have.firstMissing(in: dataRequest.currentOffset..<end) else { continue }
            // Playback reading on stops at the window (or a little past it while stalled). A fresh read
            // elsewhere (say, an index at the end of the file) is fetched right away.
            let allowedEnd = stalled ? max(windowEnd, stallAllowance) : windowEnd
            if missing >= allowedEnd && !isFreshRead(dataRequest) { continue }
            wanted = min(wanted ?? missing, missing)
        }
        if let wanted { return wanted }
        // Just after a jump, wait for the player's own read instead of guessing where the new spot is.
        if waitingForJumpAnchor { return task != nil ? cursor : nil }

        // 2. Up to `ahead` seconds past the playhead.
        if playheadByte < windowEnd, let missing = have.firstMissing(in: playheadByte..<windowEnd) {
            let continuing = task != nil && cursor == missing
            if continuing || windowEnd - missing >= resumeMargin || missing - playheadByte < resumeMargin {
                return missing
            }
        }

        // 3. The gap behind the playhead (left by a jump forward).
        if playheadByte > 0, let missing = have.firstMissing(in: 0..<playheadByte) { return missing }
        return nil
    }

    /// Starts, keeps or stops the download so it works on the most useful part of the song.
    private func replan() {
        guard !cancelled, !finished, !retryScheduled else { return }
        let target = nextTarget()
        if task != nil, target == cursor { return }
        if let running = task {
            task = nil
            running.cancel()
        }
        guard let target else { return }
        startDownload(at: target)
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if waitingForJumpAnchor, loadingRequest.contentInformationRequest == nil,
           let dataRequest = loadingRequest.dataRequest,
           dataRequest.requestsAllDataToEndOfResource || dataRequest.requestedLength >= 65_536,
           // Not playback simply reading on past what's downloaded: that would put the anchor (and the
           // window) at the download's front instead of at the new spot.
           isFreshRead(dataRequest) || have.end(containing: dataRequest.requestedOffset) != nil,
           let jumpAnchor {
            // The player's first real read after a jump: this byte plays at the time jumped to.
            anchorByte = dataRequest.requestedOffset
            anchorTime = jumpAnchor.time
            self.jumpAnchor = nil
        }
        pending.append(loadingRequest)
        processPending()
        replan()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === loadingRequest }
    }

    // MARK: Download

    /// Downloads from `offset` to the end of the gap there (the next part we already have, or the end of the file).
    private func startDownload(at offset: Int64) {
        if session == nil {
            let delegateQueue = OperationQueue()
            delegateQueue.underlyingQueue = queue
            delegateQueue.maxConcurrentOperationCount = 1
            let config = URLSessionConfiguration.default
            // With no network, wait for it to come back instead of failing right away.
            config.waitsForConnectivity = true
            config.timeoutIntervalForResource = 7 * 24 * 60 * 60
            session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        }
        var request = URLRequest(url: remoteURL)
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let gapEnd = totalLength > 0 ? (have.nextStart(after: offset) ?? totalLength) : Int64.max
        if gapEnd < totalLength {
            request.setValue("bytes=\(offset)-\(gapEnd - 1)", forHTTPHeaderField: "Range")
        } else {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        cursor = offset
        taskEnd = gapEnd
        lastDataAt = Date()
        let task = session!.dataTask(with: request)
        self.task = task
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard dataTask === task, let http = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        if http.statusCode == 206 {
            // "Content-Range: bytes 1000-1999/123456"
            if let header = http.value(forHTTPHeaderField: "Content-Range"),
               let spec = header.split(separator: " ").last {
                let parts = spec.split(separator: "/")
                if parts.count == 2, let total = Int64(parts[1]), totalLength <= 0 { totalLength = total }
                if let first = parts.first?.split(separator: "-").first, let start = Int64(first) { cursor = start }
            }
            if totalLength <= 0, cursor == 0, http.expectedContentLength > 0 { totalLength = http.expectedContentLength }
        } else if http.statusCode == 200 {
            // The whole file, whatever range we asked for: the server can't do ranges, so fetch it in one go.
            rangesUnsupported = true
            cursor = 0
            taskEnd = .max
            if http.expectedContentLength > 0 { totalLength = http.expectedContentLength }
        } else {
            completionHandler(.cancel)
            let range = dataTask.originalRequest?.value(forHTTPHeaderField: "Range") ?? "none"
            DiagLog.shared.add("  SERVER REFUSED the song: HTTP \(http.statusCode) (range \(range), \(http.mimeType ?? "no type"))")
            fail(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse, userInfo: [
                NSLocalizedDescriptionKey: "The server answered HTTP \(http.statusCode) for this song.",
            ]))
            return
        }
        if totalLength > 0, data.count < Int(totalLength) { data.count = Int(totalLength) }
        if !haveResponse || http.statusCode == 200 { mimeType = http.mimeType ?? mimeType }
        haveResponse = true
        completionHandler(.allow)
        processPending()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard dataTask === task, !chunk.isEmpty else { return }
        let start = cursor
        let end = start + Int64(chunk.count)
        if Int(end) > data.count { data.count = Int(end) }
        data.replaceSubrange(Int(start)..<Int(end), with: chunk)
        have.insert(start..<end)
        cursor = end
        lastDataAt = Date()
        retries = 0   // the connection works again, so a later drop gets a fresh set of retries
        if totalLength > 0, have.covers(0..<totalLength) {
            complete()
            return
        }
        publishProgress()
        processPending()
        replan()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.task else { return }
        self.task = nil
        if let error, (error as NSError).code == NSURLErrorCancelled { return }
        if error == nil, totalLength <= 0, haveResponse {
            // Size was never given: the file is whatever arrived.
            totalLength = Int64(data.count)
            if totalLength > 0 { complete(); return }
        }
        if error == nil, cursor >= taskEnd || (totalLength > 0 && cursor >= totalLength) {
            // That piece is done: pick the next one.
            replan()
            return
        }
        // Dropped or ended early. Keep the pieces we have and pick up from there, like a torrent client would.
        // Keep trying (waits of 1, 2, 4 … then every 15 s) for as long as this song is loaded, however long
        // the network is gone: playback picks up again as soon as there is a connection.
        retries += 1
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + Self.retryDelay(retries)) { [self] in
            retryScheduled = false
            replan()
        }
    }

    private func complete() {
        guard !finished else { return }
        finished = true
        let running = task
        task = nil
        running?.cancel()
        if totalLength > 0, data.count > Int(totalLength) { data.count = Int(totalLength) }
        publishProgress()
        session?.finishTasksAndInvalidate()
        processPending()
        onComplete(data, mimeType)
    }

    private func fail(_ error: Error) {
        progressLock.lock(); gaveUp = true; progressLock.unlock()
        pending.forEach { $0.finishLoading(with: error) }
        pending.removeAll()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        cancelled = true
    }

    // MARK: Serving bytes

    private func processPending() {
        pending.removeAll { fill($0) }
    }

    /// Answers as much of the request as is downloaded. Returns true once the request is complete.
    private func fill(_ request: AVAssetResourceLoadingRequest) -> Bool {
        guard haveResponse else { return false }

        if let info = request.contentInformationRequest {
            let length = totalLength > 0 ? totalLength : (finished ? Int64(data.count) : -1)
            guard length > 0 else { return false } // size unknown until the download ends
            info.contentType = UTType(mimeType: mimeType)?.identifier ?? UTType.mp3.identifier
            info.contentLength = length
            info.isByteRangeAccessSupported = true
        }

        guard let dataRequest = request.dataRequest else {
            request.finishLoading()
            return true
        }

        let fileEnd = totalLength > 0 ? totalLength : Int64.max
        let requestedEnd = dataRequest.requestsAllDataToEndOfResource
            ? fileEnd
            : min(fileEnd, dataRequest.requestedOffset + Int64(dataRequest.requestedLength))
        let start = dataRequest.currentOffset
        if start < requestedEnd, let rangeEnd = have.end(containing: start) {
            let end = min(rangeEnd, requestedEnd)
            if end > start { dataRequest.respond(with: data.subdata(in: Int(start)..<Int(end))) }
        }

        let done = dataRequest.currentOffset >= requestedEnd
            || (finished && dataRequest.currentOffset >= Int64(data.count))
        if done { request.finishLoading() }
        return done
    }
}
