import Foundation

#if canImport(MediaPlayer)
import MediaPlayer
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
#endif

/// The lifecycle state of an audiobook playback session.
public enum AudiobookPlaybackStatus: String, Sendable, Equatable, Hashable, Codable {
    /// No audiobook has been prepared.
    case idle

    /// Playback is prepared and waiting to start.
    case ready

    /// Audio is currently playing.
    case playing

    /// Playback is paused.
    case paused

    /// Playback reached the end of the audiobook.
    case ended

    /// Playback stopped because of an error.
    case failed
}

enum AudiobookPlaybackEvent: Sendable, Equatable {
    case ready(BookReaderPlaybackState)
    case stateChanged(BookReaderPlaybackState)
    case positionChanged(BookReaderPlaybackState)
    case trackChanged(index: Int, title: String?)
    case ended
    case error(BookError)
}

@MainActor
final class AudiobookPlayer {
    let book: Book
    var pausesAtEndOfTrack = false
    var events: AsyncStream<AudiobookPlaybackEvent> {
        eventHub.stream()
    }

    private let timeline: AudiobookTimeline
    private let reader: ReaderStateActor
    private let resourceStore: AudioResourceStore
    private let engine: any AudiobookPlaybackEngine
    private let eventHub = EventHub<AudiobookPlaybackEvent>()
    private var engineEventTask: Task<Void, Never>?
    private var position: Position = .start
    private var status: AudiobookPlaybackStatus = .idle
    private var playbackRate: Float = 1
    private var isPrepared = false
    private var lastPersistedTimestamp: Double?
    #if canImport(MediaPlayer)
    private var artwork: MPMediaItemArtwork?
    private var remoteCommandTargets: [(command: MPRemoteCommand, token: Any)] = []
    #endif

    convenience init(
        book: Book,
        options: OpenOptions = OpenOptions(),
        stateStore: (any ReaderStateStore)? = nil,
        engine: (any AudiobookPlaybackEngine)? = nil
    ) throws {
        try self.init(
            book: book,
            options: options,
            reader: ReaderStateActor(book: book, stateStore: stateStore),
            engine: engine
        )
    }

    init(
        book: Book,
        options: OpenOptions,
        reader: ReaderStateActor,
        engine: (any AudiobookPlaybackEngine)? = nil
    ) throws {
        timeline = try AudiobookTimeline(book: book)
        self.book = book
        self.reader = reader
        resourceStore = AudioResourceStore(book: book, options: options)
        if let engine {
            self.engine = engine
        } else {
            #if canImport(AVFoundation)
            self.engine = AVFoundationAudiobookEngine()
            #else
            throw BookError.renderingFailed("AVFoundation is unavailable on this platform")
            #endif
        }
        startEngineEvents()
    }

    deinit {
        engineEventTask?.cancel()
    }

    func prepare() async throws {
        guard !isPrepared else { return }
        try await reader.restore()
        let restored = await reader.position
        position = normalized(restored)
        try await loadCurrentTrack()
        #if canImport(MediaPlayer)
        if let data = (book.assets.first(where: { $0.id == book.metadata.coverAssetID })
            ?? book.assets.first(where: { $0.mediaType.hasPrefix("image/") && ($0.id.localizedCaseInsensitiveContains("cover") || $0.href.localizedCaseInsensitiveContains("cover")) }))?.data {
            // MediaPlayer requests artwork on its own queue, independently of the player.
            #if canImport(UIKit)
            if let image = UIImage(data: data) {
                artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
            }
            #elseif canImport(AppKit)
            if let image = NSImage(data: data),
               let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let size = image.size
                artwork = MPMediaItemArtwork(boundsSize: size) { @Sendable _ in
                    NSImage(cgImage: pixels, size: size)
                }
            }
            #endif
        }
        #endif
        isPrepared = true
        status = .ready
        let snapshot = snapshot()
        eventHub.yield(.ready(snapshot))
        updateNowPlaying(snapshot)
    }

    func play() async throws {
        try await prepare()
        if status == .ended || (position.progression >= 1 && timeline.nextTrack(from: position) == nil) {
            try await seek(to: timeline.startPosition(ofTrackAt: 0))
        }
        engine.play(rate: playbackRate)
        status = .playing
        emitStateChanged()
    }

    func pause() async throws {
        engine.pause()
        status = .paused
        try await persistCurrentPosition()
        emitStateChanged()
    }

    func seek(to target: Position) async throws {
        try await prepare()
        let destination = normalized(target)
        let changesTrack = destination.spineIndex != position.spineIndex
        if status == .ended { status = .paused }
        position = destination
        if changesTrack {
            try await loadCurrentTrack()
        } else {
            engine.seek(to: destination.timestamp ?? 0)
        }
        try await persistCurrentPosition()
        emitPositionChanged()
    }

    func seek(toTimestamp timestamp: Double) async throws {
        try await seek(to: timeline.position(trackIndex: position.spineIndex, timestamp: timestamp))
    }

    func nextTrack() async throws -> Bool {
        try await prepare()
        guard let next = timeline.nextTrack(from: position) else { return false }
        try await seek(to: next)
        return true
    }

    func previousTrack(restartsAfter seconds: Double = 5) async throws -> Bool {
        try await prepare()
        let start = timeline.startPosition(ofTrackAt: position.spineIndex)
        if (position.timestamp ?? 0) - (start.timestamp ?? 0) > max(seconds, 0) {
            try await seek(to: start)
            return true
        }
        guard let previous = timeline.previousTrack(from: position) else {
            try await seek(to: start)
            return false
        }
        try await seek(to: previous)
        return true
    }

    func setRate(_ rate: Float) {
        playbackRate = min(max(rate, 0.5), 3)
        if engine.isPlaying {
            engine.play(rate: playbackRate)
        }
        emitStateChanged()
    }

    func currentSnapshot() -> BookReaderPlaybackState {
        snapshot()
    }

    func currentPosition() -> Position {
        position
    }

    func addBookmark(note: String? = nil) async throws -> ReadingBookmark {
        await reader.sync(to: position)
        return try await reader.addBookmark(note: note)
    }

    func bookmarks() async -> [ReadingBookmark] {
        await reader.bookmarksList()
    }

    func updateBookmark(id: UUID, note: String?) async throws {
        try await reader.updateBookmark(id: id, note: note)
    }

    func removeBookmark(id: UUID) async throws {
        try await reader.removeBookmark(id: id)
    }

    func activateRemoteCommands(skipInterval: Double = 15) {
        #if canImport(MediaPlayer)
        deactivateRemoteCommands()
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: max(skipInterval, 1))]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: max(skipInterval, 1))]

        addTarget(to: center.playCommand) { [weak self] _ in
            Task { @MainActor [weak self] in try? await self?.play() }
            return .success
        }
        addTarget(to: center.pauseCommand) { [weak self] _ in
            Task { @MainActor [weak self] in try? await self?.pause() }
            return .success
        }
        addTarget(to: center.nextTrackCommand) { [weak self] _ in
            Task { @MainActor [weak self] in _ = try? await self?.nextTrack() }
            return .success
        }
        addTarget(to: center.previousTrackCommand) { [weak self] _ in
            Task { @MainActor [weak self] in _ = try? await self?.previousTrack() }
            return .success
        }
        addTarget(to: center.skipForwardCommand) { [weak self] event in
            guard let interval = (event as? MPSkipIntervalCommandEvent)?.interval else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self else { return }
                try? await self.seek(
                    toTimestamp: (self.currentPosition().timestamp ?? 0) + interval
                )
            }
            return .success
        }
        addTarget(to: center.skipBackwardCommand) { [weak self] event in
            guard let interval = (event as? MPSkipIntervalCommandEvent)?.interval else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self else { return }
                try? await self.seek(
                    toTimestamp: (self.currentPosition().timestamp ?? 0) - interval
                )
            }
            return .success
        }
        addTarget(to: center.changePlaybackPositionCommand) { [weak self] event in
            guard let time = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in
                guard let self, time.isFinite else { return }
                let start = self.timeline.startPosition(ofTrackAt: self.position.spineIndex)
                try? await self.seek(toTimestamp: (start.timestamp ?? 0) + time)
            }
            return .success
        }
        #endif
    }

    func deactivateRemoteCommands() {
        #if canImport(MediaPlayer)
        for target in remoteCommandTargets {
            target.command.removeTarget(target.token)
        }
        remoteCommandTargets.removeAll()
        #endif
    }

    func shutdown(removesTemporaryAudio: Bool = true) async {
        engine.pause()
        try? await persistCurrentPosition()
        engine.shutdown()
        engineEventTask?.cancel()
        engineEventTask = nil
        if removesTemporaryAudio {
            try? await resourceStore.removeAll()
        }
        deactivateRemoteCommands()
        clearNowPlaying()
    }

    private func startEngineEvents() {
        let stream = engine.events
        engineEventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.handleEngineEvent(event)
            }
        }
    }

    private func handleEngineEvent(_ event: AudiobookEngineEvent) async {
        switch event {
        case .ready:
            break
        case let .timeChanged(timestamp):
            position = timeline.position(trackIndex: position.spineIndex, timestamp: timestamp)
            await reader.sync(to: position)
            if shouldPersist(timestamp: timestamp) {
                try? await reader.go(to: position)
                lastPersistedTimestamp = timestamp
            }
            // The system advances Now Playing from its elapsed time and rate. Refresh it on seeks and state changes.
            eventHub.yield(.positionChanged(snapshot()))
        case let .playingChanged(isPlaying):
            status = isPlaying ? .playing : (isPrepared ? .paused : .idle)
            emitStateChanged()
        case .ended:
            if pausesAtEndOfTrack {
                pausesAtEndOfTrack = false
                status = .paused
            }
            if let next = timeline.nextTrack(from: position) {
                position = next
                do {
                    try await loadCurrentTrack()
                    emitStateChanged()
                    try await persistCurrentPosition()
                } catch is CancellationError {
                    return
                } catch {
                    report(error)
                }
            } else {
                status = .ended
                if timeline.duration(ofTrackAt: position.spineIndex) > 0 {
                    position = normalized(Position(spineIndex: position.spineIndex, progression: 1))
                }
                try? await persistCurrentPosition()
                eventHub.yield(.ended)
                emitStateChanged()
            }
        case let .failed(error):
            report(error)
        }
    }

    private func loadCurrentTrack() async throws {
        let index = position.spineIndex
        let url = try await resourceStore.url(forTrackAt: index)
        try Task.checkCancellation()
        guard index == position.spineIndex else { throw CancellationError() }
        let chapter = book.readingOrder[index]
        try await engine.load(
            url: url,
            clipBegin: chapter.audio?.clipBegin ?? 0,
            clipEnd: chapter.audio?.clipEnd
        )
        try Task.checkCancellation()
        guard index == position.spineIndex else { throw CancellationError() }
        engine.seek(to: position.timestamp ?? chapter.audio?.clipBegin ?? 0)
        // An interruption or timer may have paused playback while the asset loaded.
        if status == .playing {
            engine.play(rate: playbackRate)
        }
        eventHub.yield(.trackChanged(index: index, title: chapter.title))
        updateNowPlaying(snapshot())
    }

    private func normalized(_ value: Position) -> Position {
        guard !book.readingOrder.isEmpty else { return .start }
        let index = min(max(value.spineIndex, 0), book.readingOrder.count - 1)
        let chapter = book.readingOrder[index]
        let begin = chapter.audio?.clipBegin ?? 0
        let duration = timeline.duration(ofTrackAt: index)
        let timestamp = value.timestamp ?? begin + value.progression * duration
        return timeline.position(trackIndex: index, timestamp: timestamp)
    }

    private func snapshot() -> BookReaderPlaybackState {
        BookReaderPlaybackState(
            status: status,
            position: position,
            rate: playbackRate,
            trackDuration: timeline.duration(ofTrackAt: position.spineIndex),
            totalProgression: timeline.globalProgression(for: position),
            pausesAtEndOfTrack: pausesAtEndOfTrack
        )
    }

    private func shouldPersist(timestamp: Double) -> Bool {
        guard let lastPersistedTimestamp else { return true }
        return abs(timestamp - lastPersistedTimestamp) >= 5
    }

    private func persistCurrentPosition() async throws {
        let saved = position
        try await reader.go(to: saved)
        lastPersistedTimestamp = saved.timestamp
    }

    private func emitStateChanged() {
        let snapshot = snapshot()
        eventHub.yield(.stateChanged(snapshot))
        updateNowPlaying(snapshot)
    }

    private func emitPositionChanged() {
        let snapshot = snapshot()
        eventHub.yield(.positionChanged(snapshot))
        updateNowPlaying(snapshot)
    }

    private func report(_ error: Error) {
        let bookError = BookError.from(error)
        status = .failed
        eventHub.yield(.error(bookError))
        emitStateChanged()
    }

    private func updateNowPlaying(_ snapshot: BookReaderPlaybackState) {
        #if canImport(MediaPlayer)
        let clipBegin = book.readingOrder.indices.contains(snapshot.position.spineIndex)
            ? book.readingOrder[snapshot.position.spineIndex].audio?.clipBegin ?? 0
            : 0
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: book.readingOrder.indices.contains(snapshot.position.spineIndex)
                ? book.readingOrder[snapshot.position.spineIndex].title ?? book.metadata.title
                : book.metadata.title,
            MPMediaItemPropertyAlbumTitle: book.metadata.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(
                (snapshot.position.timestamp ?? clipBegin) - clipBegin,
                0
            ),
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.status == .playing ? snapshot.rate : 0,
            MPNowPlayingInfoPropertyPlaybackQueueIndex: snapshot.position.spineIndex,
            MPNowPlayingInfoPropertyPlaybackQueueCount: book.readingOrder.count,
        ]
        if let author = book.metadata.authors.first {
            info[MPMediaItemPropertyArtist] = author
        }
        if let duration = snapshot.trackDuration {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }

    #if canImport(MediaPlayer)
    private func addTarget(
        to command: MPRemoteCommand,
        handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
        let token = command.addTarget(handler: handler)
        remoteCommandTargets.append((command, token))
    }
    #endif

    private func clearNowPlaying() {
        #if canImport(MediaPlayer)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #endif
    }
}
