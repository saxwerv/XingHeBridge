import Foundation

enum ContinuityApp: String, Codable, Sendable, Equatable {
    case bilibili
    case web
}

enum ContinuityLinkKind: String, Codable, Sendable, Equatable {
    case bilibiliVideo
    case bilibiliShortLink
    case webPage
}

struct ContinuityLink: Equatable, Sendable {
    let app: ContinuityApp
    let kind: ContinuityLinkKind
    let contentId: String
    let canonicalUrl: String
    let needsShortLinkResolution: Bool
    let positionMs: Int?
}

/// Pure, deterministic link parsing for share-sheet input.
///
/// It only looks at the URL/text the user shared. It never reads Bilibili
/// cookies, accounts, playback progress or private APIs.
enum ContinuityLinkParser {
    // These raw literals are also exercised by scripts/check-ios-sources.mjs
    // on Windows, where a Swift toolchain is unavailable.
    static let bvPattern = #"BV[0-9A-Za-z]{10}"#
    static let avPattern = #"av[0-9]{6,20}"#
    static let urlPattern = #"https?://[^\s<>"'，。；！？、）】》]+"#
    static let bilibiliSchemePattern = #"bilibili://[^\s<>"']+"#
    static let bareHostPattern = #"(?:^|[\s（(【\[])((?:b23\.tv|(?:www\.|m\.)?bilibili\.com)/[^\s<>"'，。；！？、）】》]+)"#

    private static let boundedBVPattern =
        #"(?<![0-9A-Za-z])BV[0-9A-Za-z]{10}(?![0-9A-Za-z])"#
    private static let boundedAVPattern =
        #"(?<![0-9A-Za-z])av[0-9]{6,20}(?![0-9A-Za-z])"#

    static func parse(_ raw: String) -> ContinuityLink? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let url = firstURL(in: text) {
            return parse(url)
        }
        if let bvid = firstBVID(in: text) {
            return makeBilibiliVideo(bvid: bvid, page: nil)
        }
        return nil
    }

    static func parse(_ url: URL) -> ContinuityLink? {
        parse(url, redirectDepth: 0)
    }

    private static func parse(
        _ url: URL,
        redirectDepth: Int
    ) -> ContinuityLink? {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""

        if scheme == "bilibili" {
            guard let bvid = firstBVID(in: url.absoluteString) else { return nil }
            return makeBilibiliVideo(
                videoId: bvid,
                page: pageNumber(in: url),
                positionMs: positionMs(in: url)
            )
        }

        guard scheme == "http" || scheme == "https" else { return nil }

        if redirectDepth < 2,
           isBilibiliHost(host),
           let redirected = unwrapBilibiliRedirect(url),
           let parsed = parse(redirected, redirectDepth: redirectDepth + 1),
           parsed.kind != .webPage {
            return parsed
        }

        if host == "b23.tv" || host == "www.b23.tv" || host == "m.b23.tv" {
            if let videoId = firstVideoID(in: url.path) {
                return makeBilibiliVideo(videoId: videoId, page: pageNumber(in: url))
            }
            let code = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let shortCode = code.isEmpty ? "b23" : code
            return ContinuityLink(
                app: .bilibili,
                kind: .bilibiliShortLink,
                contentId: shortCode,
                canonicalUrl: "https://b23.tv/\(shortCode)",
                needsShortLinkResolution: true,
                positionMs: nil
            )
        }

        if isBilibiliHost(host) {
            if let videoId = firstVideoID(in: url.path)
                ?? firstVideoID(in: url.absoluteString) {
                return makeBilibiliVideo(
                    videoId: videoId,
                    page: pageNumber(in: url),
                    positionMs: positionMs(in: url)
                )
            }
        }

        return makeWebPage(url: url)
    }

    static func firstBVID(in text: String) -> String? {
        guard let match = firstMatch(
            pattern: boundedBVPattern,
            in: text,
            options: .caseInsensitive
        ) else {
            return nil
        }
        return "BV" + String(match.dropFirst(2))
    }

    /// Accepts the two public Bilibili video-id forms shown in shared pages:
    /// BV ids and legacy av ids. Text after an id is never interpreted.
    static func firstVideoID(in text: String) -> String? {
        if let bvid = firstBVID(in: text) {
            return bvid
        }
        guard let match = firstMatch(
            pattern: boundedAVPattern,
            in: text,
            options: .caseInsensitive
        ) else {
            return nil
        }
        return "av" + String(match.dropFirst(2))
    }

    static func makeBilibiliVideo(bvid: String, page: Int?) -> ContinuityLink {
        makeBilibiliVideo(videoId: bvid, page: page, positionMs: nil)
    }

    static func makeBilibiliVideo(
        videoId: String,
        page: Int?,
        positionMs: Int? = nil
    ) -> ContinuityLink {
        var canonical = "https://www.bilibili.com/video/\(videoId)"
        var query: [String] = []
        if let page, page > 1 {
            query.append("p=\(page)")
        }
        if let positionMs, positionMs > 0 {
            query.append("t=\(positionMs / 1000)")
        }
        if !query.isEmpty {
            canonical += "?" + query.joined(separator: "&")
        }
        return ContinuityLink(
            app: .bilibili,
            kind: .bilibiliVideo,
            contentId: videoId,
            canonicalUrl: canonical,
            needsShortLinkResolution: false,
            positionMs: positionMs
        )
    }

    static func makeWebPage(url: URL) -> ContinuityLink? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        if components.scheme?.lowercased() == "http" {
            components.scheme = "https"
        }
        guard let canonical = components.url?.absoluteString,
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        return ContinuityLink(
            app: .web,
            kind: .webPage,
            contentId: host,
            canonicalUrl: canonical,
            needsShortLinkResolution: false,
            positionMs: nil
        )
    }

    static func isBilibiliHost(_ host: String) -> Bool {
        host == "bilibili.com" || host.hasSuffix(".bilibili.com")
    }

    /// Safari sometimes follows Bilibili's "open in app" landing page before
    /// the share sheet captures the page. That wrapper carries the original
    /// video URL in `preUrl`, while its own URL can exceed the relay's 2048
    /// character bound. Unwrap only one public Bilibili redirect layer.
    static func unwrapBilibiliRedirect(_ url: URL) -> URL? {
        guard let components = URLComponents(
            url: url,
            resolvingAgainstBaseURL: false
        ),
        let host = components.host?.lowercased(),
        isBilibiliHost(host),
        components.path.lowercased().contains("download_app"),
        let raw = components.queryItems?
            .first(where: { $0.name.lowercased() == "preurl" })?
            .value else {
            return nil
        }

        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while candidate.contains("%"),
              let decoded = candidate.removingPercentEncoding,
              decoded != candidate {
            candidate = decoded
        }
        guard let inner = URL(string: candidate),
              let scheme = inner.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return inner
    }

    // MARK: - URL extraction from shared text

    static func firstURL(in text: String) -> URL? {
        let httpCandidates = allMatches(
            pattern: urlPattern,
            in: text,
            options: .caseInsensitive
        )
            .map(trimTrailingPunctuation)

        var firstWeb: URL?
        for candidate in httpCandidates {
            guard let url = URL(string: candidate) else { continue }
            if let link = parse(url), link.app == .bilibili {
                return url
            }
            if firstWeb == nil {
                firstWeb = url
            }
        }
        if let firstWeb { return firstWeb }

        if let custom = firstMatch(
            pattern: bilibiliSchemePattern,
            in: text,
            options: .caseInsensitive
        ),
           let url = URL(string: custom) {
            return url
        }

        if let bare = firstMatch(
            pattern: bareHostPattern,
            in: text,
            group: 1,
            options: .caseInsensitive
        ),
           let url = URL(string: "https://" + trimTrailingPunctuation(bare)) {
            return url
        }

        return nil
    }

    private static func pageNumber(in url: URL) -> Int? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems,
              let rawValue = queryItems.first(where: {
                  $0.name.lowercased() == "p"
              })?.value,
              let page = Int(rawValue) else {
            return nil
        }
        return page
    }

    private static func positionMs(in url: URL) -> Int? {
        guard let components = URLComponents(
            url: url,
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        let items = components.queryItems ?? []
        for key in ["t", "start"] {
            if let rawValue = items.first(where: {
                $0.name.lowercased() == key
            })?.value,
               let seconds = Int(rawValue), seconds > 0 {
                return seconds * 1000
            }
        }
        if let fragment = components.fragment {
            for part in fragment.split(separator: "&") {
                let pair = part.split(separator: "=", maxSplits: 1)
                    .map(String.init)
                if pair.count == 2,
                   ["t", "start"].contains(pair[0].lowercased()),
                   let seconds = Int(pair[1]), seconds > 0 {
                    return seconds * 1000
                }
            }
        }
        return nil
    }

    private static func trimTrailingPunctuation(_ value: String) -> String {
        var result = value
        let punctuation = CharacterSet(charactersIn: ".,;:!?)]}>，。；：！？、）】》\"'")
        while let last = result.last,
              let scalar = last.unicodeScalars.first,
              punctuation.contains(scalar) {
            result.removeLast()
        }
        return result
    }

    private static func firstMatch(
        pattern: String,
        in text: String,
        group: Int = 0,
        options: NSRegularExpression.Options = []
    ) -> String? {
        allMatches(pattern: pattern, in: text, group: group, options: options).first
    }

    private static func allMatches(
        pattern: String,
        in text: String,
        group: Int = 0,
        options: NSRegularExpression.Options = []
    ) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            guard group < match.numberOfRanges,
                  let matchRange = Range(match.range(at: group), in: text) else {
                return nil
            }
            return String(text[matchRange])
        }
    }
}

/// Best-effort redirect resolution for b23.tv short links. This is a public
/// HTTP redirect only; failure keeps the original short link in the record.
enum ContinuityLinkResolver {
    static func resolveShortLink(
        _ link: ContinuityLink,
        session: URLSession = .shared
    ) async -> ContinuityLink {
        guard link.needsShortLinkResolution,
              let url = URL(string: link.canonicalUrl) else {
            return link
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 4
        request.httpShouldHandleCookies = false
        request.setValue("text/html", forHTTPHeaderField: "Accept")

        do {
            let (_, response) = try await session.data(for: request)
            guard let finalURL = response.url else { return link }
            if let bvid = ContinuityLinkParser.firstBVID(in: finalURL.absoluteString) {
                return ContinuityLinkParser.makeBilibiliVideo(bvid: bvid, page: nil)
            }
            if let parsed = ContinuityLinkParser.parse(finalURL),
               parsed.kind == .bilibiliVideo {
                return parsed
            }
        } catch {
            // Keep the readable short link; the browser can still follow it.
        }
        return link
    }
}
