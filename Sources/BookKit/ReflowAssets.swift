import Foundation

enum ReflowAssets {
    /// Validate the markup before inserting local bytes. Expanding a chapter's
    /// illustrations first would run every markup filter over the Base64 data.
    @concurrent static func inline(in html: String, assets: [Asset]) async throws -> String {
        guard !assets.isEmpty else { return html }
        let pattern = #"(?i)(src|href)\s*=\s*(?:"bookkit://asset/([^"]+)"|'bookkit://asset/([^']+)')"#
        let regex = try NSRegularExpression(pattern: pattern)
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        guard !matches.isEmpty else { return html }
        var output = ""
        var cursor = html.startIndex
        for match in matches {
            try Task.checkCancellation()
            let doubleQuoted = match.range(at: 2).location != NSNotFound
            guard let range = Range(match.range, in: html),
                  let attr = Range(match.range(at: 1), in: html),
                  let value = Range(match.range(at: doubleQuoted ? 2 : 3), in: html) else { continue }
            let rawID = String(html[value])
            let id = rawID.removingPercentEncoding ?? rawID
            guard let asset = assets.last(where: { $0.id == id && $0.data?.isEmpty == false }),
                  let data = asset.data else { continue }

            // Only generated attributes and encoded bytes may enter the checked markup.
            let type = asset.mediaType
            let validType = type.wholeMatch(of: /[A-Za-z0-9.+_-]+\/[A-Za-z0-9.+_-]+/) != nil
            let mime = validType ? type : "application/octet-stream"
            let quote = doubleQuoted ? "\"" : "'"
            output += html[cursor..<range.lowerBound]
            output += "\(html[attr])=\(quote)data:\(mime);base64,"
            output += data.base64EncodedString()
            output += quote
            if mime.lowercased().hasPrefix("image/") {
                output += " data-bookkit-image=\(quote)\(Data(asset.id.utf8).base64EncodedString())\(quote)"
            }
            cursor = range.upperBound
        }
        output += html[cursor...]
        return output
    }
}
