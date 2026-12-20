import Foundation

enum AudiobookEngineEvent: Sendable, Equatable {
    case ready(duration: Double?)
    case timeChanged(Double)
    case playingChanged(Bool)
    case ended
    case failed(BookError)
}

@MainActor
protocol AudiobookPlaybackEngine: AnyObject {
    var events: AsyncStream<AudiobookEngineEvent> { get }
    var duration: Double? { get }
    var isPlaying: Bool { get }
    var rate: Float { get }

    func load(url: URL, clipBegin: Double, clipEnd: Double?) async throws
    func play(rate: Float)
    func pause()
    func seek(to timestamp: Double)
    func shutdown()
}

extension AudiobookPlaybackEngine {
    func shutdown() {}
}

#if canImport(AVFoundation)
import AVFoundation

@MainActor
final class AVFoundationAudiobookEngine: AudiobookPlaybackEngine {
    public var events: AsyncStream<AudiobookEngineEvent> {
        eventHub.stream()
    }
    public private(set) var duration: Double?
    public var isPlaying: Bool { player.rate != 0 }
    public var rate: Float { player.rate }

    private let player = AVPlayer()
    private let eventHub = EventHub<AudiobookEngineEvent>()
    private weak var loadingAsset: AVURLAsset?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var clipBegin: Double = 0
    private var clipEnd: Double?

    public init() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                let seconds = self.player.currentTime().seconds
                guard seconds.isFinite, seconds >= self.clipBegin else { return }
                self.eventHub.yield(.timeChanged(seconds))
            }
        }
    }

    isolated deinit {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    public func load(url: URL, clipBegin: Double, clipEnd: Double?) async throws {
        player.pause()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }

        let asset = AVURLAsset(url: url)
        loadingAsset = asset
        #if os(visionOS)
        guard url.isFileURL else {
            throw BookError.protectedContent(
                ContentProtection(
                    kind: .audioDRM,
                    scheme: "remote audio protection cannot be verified on visionOS",
                    resource: url.absoluteString
                )
            )
        }
        try AudioProtectionProbe.validateFile(at: url)
        #else
        let hasProtectedContent: Bool
        do {
            hasProtectedContent = try await asset.load(.hasProtectedContent)
        } catch {
            throw BookError.renderingFailed("Unable to inspect audio protection: \(error)")
        }
        guard !hasProtectedContent else {
            throw BookError.protectedContent(
                ContentProtection(
                    kind: .audioDRM,
                    scheme: "AVFoundation protected content",
                    resource: url.lastPathComponent
                )
            )
        }
        #endif

        let playable: Bool
        do {
            playable = try await asset.load(.isPlayable)
        } catch {
            throw BookError.renderingFailed("Unable to inspect audio asset: \(error)")
        }
        guard playable else {
            throw BookError.renderingFailed("Audio resource is not playable")
        }

        let assetDuration = try? await asset.load(.duration)
        let seconds = assetDuration.map(CMTimeGetSeconds).flatMap {
            $0.isFinite && $0 >= 0 ? $0 : nil
        }
        try Task.checkCancellation()
        guard loadingAsset === asset else { throw CancellationError() }
        loadingAsset = nil
        guard clipBegin.isFinite, clipEnd?.isFinite != false else {
            throw BookError.renderingFailed("Invalid audio clip bounds")
        }
        self.clipBegin = max(clipBegin, 0)
        self.clipEnd = clipEnd.map { max($0, self.clipBegin) }
        if let clipEnd = self.clipEnd {
            duration = clipEnd - self.clipBegin
        } else if let seconds {
            duration = max(seconds - self.clipBegin, 0)
        } else {
            duration = nil
        }

        let item = AVPlayerItem(asset: asset)
        // Use a single end notification for both a file and a chapter within a file.
        // An explicit pause here would cancel playback of the next chapter.
        if let end = self.clipEnd {
            item.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600)
        }
        player.replaceCurrentItem(with: item)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { @Sendable [weak self, id = ObjectIdentifier(item)] _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadingAsset == nil, let current = self.player.currentItem,
                      id == ObjectIdentifier(current) else { return }
                self.eventHub.yield(.ended)
            }
        }
        seek(to: self.clipBegin)
        eventHub.yield(.ready(duration: duration))
    }

    public func play(rate: Float = 1) {
        player.playImmediately(atRate: min(max(rate, 0.5), 3))
        eventHub.yield(.playingChanged(true))
    }

    public func pause() {
        player.pause()
        eventHub.yield(.playingChanged(false))
    }

    public func seek(to timestamp: Double) {
        guard timestamp.isFinite else { return }
        let upper = clipEnd ?? timestamp
        let clamped = min(max(timestamp, clipBegin), max(upper, clipBegin))
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    public func shutdown() {
        loadingAsset = nil
        pause()
        player.replaceCurrentItem(with: nil)
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}
#endif
