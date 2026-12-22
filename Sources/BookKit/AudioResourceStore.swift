import Foundation

actor AudioResourceStore {
    private let book: Book
    private let allowsNetwork: Bool
    private let directory: URL
    private var materializedURLs: [Int: URL] = [:]

    public init(book: Book, options: OpenOptions = OpenOptions()) {
        self.book = book
        allowsNetwork = options.allowsNetwork
        let root = options.tempDirectory ?? FileManager.default.temporaryDirectory
        directory = root
            .appendingPathComponent("BookKitAudio", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    public func url(forTrackAt index: Int) throws -> URL {
        guard book.readingOrder.indices.contains(index) else {
            throw BookError.navigationFailed("Audiobook track index is out of bounds")
        }
        let chapter = book.readingOrder[index]
        let assetIndex = chapter.resourceID.flatMap { id in
            book.assets.firstIndex(where: { $0.id == id })
        } ?? book.assets.firstIndex(where: { $0.href == chapter.href })
        if let assetIndex {
            let asset = book.assets[assetIndex]
            if let file = asset.audioFileURL { return file }
            if let cached = materializedURLs[assetIndex] { return cached }
            if let payload = asset.data {
                return try materialize(payload, asset: asset, at: assetIndex)
            }
        }
        return try remoteURL(for: chapter, index: index)
    }

    private func materialize(_ payload: Data, asset: Asset, at index: Int) throws -> URL {
        try AudioProtectionProbe.validate(payload, resource: asset.href)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = Self.pathExtension(href: asset.href, mediaType: asset.mediaType)
        let url = directory.appendingPathComponent("track-\(index + 1)").appendingPathExtension(ext)
        try payload.write(to: url, options: .atomic)
        materializedURLs[index] = url
        return url
    }

    private func remoteURL(for chapter: Chapter, index: Int) throws -> URL {
        guard let url = URL(string: chapter.href), let scheme = url.scheme?.lowercased() else {
            throw BookError.missingAsset("No payload or absolute URL for audio track \(index + 1)")
        }
        if scheme == "http" || scheme == "https" {
            guard allowsNetwork else {
                throw BookError.io("Network audio is disabled by OpenOptions")
            }
            #if os(visionOS)
            throw BookError.protectedContent(
                ContentProtection(
                    kind: .audioDRM,
                    scheme: "remote audio protection cannot be verified on visionOS",
                    resource: url.absoluteString
                )
            )
            #else
            return url
            #endif
        }
        throw BookError.missingAsset("Audio track has no embedded data or permitted network URL: \(scheme)")
    }

    public func removeAll() throws {
        materializedURLs.removeAll()
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private static func pathExtension(href: String, mediaType: String?) -> String {
        let rawPath = href.split(separator: "#", maxSplits: 1).first.map(String.init) ?? href
        let pathExtension = (rawPath as NSString).pathExtension
        if !pathExtension.isEmpty { return pathExtension }
        switch mediaType?.lowercased() {
        case "audio/mpeg": return "mp3"
        case "audio/mp4": return "m4a"
        case "audio/aac": return "aac"
        case "audio/wav": return "wav"
        case "audio/ogg": return "ogg"
        case "audio/opus": return "opus"
        case "audio/flac": return "flac"
        default: return "audio"
        }
    }
}
