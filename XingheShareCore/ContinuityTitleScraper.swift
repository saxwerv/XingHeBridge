import Foundation

enum ContinuityText {
    static func cleanTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let decoded = ContinuityHTML.decodeEntities(raw)
        let collapsed = decoded
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(200))
    }

    static func summary(_ raw: String, limit: Int = 80) -> String? {
        guard let cleaned = cleanTitle(raw) else { return nil }
        return String(cleaned.prefix(limit))
    }

    /// OTP-like text stays a text item. BLELive may copy it to the clipboard,
    /// but the router must never auto-fill it into a third-party app.
    static func looksLikeOTP(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(
            of: #"^\d{4,8}$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        return trimmed.range(
            of: #"(?i)(验证码|code|otp)[^\d]{0,12}\d{4,8}"#,
            options: .regularExpression
        ) != nil
    }
}

/// Fetches only the public OpenGraph title of a Bilibili video page.
///
/// No cookies, account state, Bilibili API or private endpoint is used. If the
/// page cannot be read the caller falls back to a generic title.
enum ContinuityTitleScraper {
    static func fetchPublicOpenGraphTitle(
        for url: URL,
        session: URLSession = .shared
    ) async -> String? {
        guard isPublicBilibiliVideoPage(url) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 4
        request.httpShouldHandleCookies = false
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.setValue(
            "XingheBridge/1.0 (public metadata only)",
            forHTTPHeaderField: "User-Agent"
        )

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return nil
            }
            let prefix = Data(data.prefix(512 * 1024))
            guard let html = String(data: prefix, encoding: .utf8) else { return nil }
            return extractOpenGraphTitle(fromHTML: html)
        } catch {
            return nil
        }
    }

    static func isPublicBilibiliVideoPage(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              ContinuityLinkParser.isBilibiliHost(host),
              url.path.contains("/video/"),
              ContinuityLinkParser.firstVideoID(in: url.absoluteString) != nil else {
            return false
        }
        return true
    }

    static func extractOpenGraphTitle(fromHTML html: String) -> String? {
        let metaPattern = #"<meta\b[^>]*>"#
        guard let regex = try? NSRegularExpression(
            pattern: metaPattern,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        for match in regex.matches(in: html, options: [], range: range) {
            guard let tagRange = Range(match.range, in: html) else { continue }
            let tag = String(html[tagRange])
            let property = attributeValue(in: tag, name: "property")
                ?? attributeValue(in: tag, name: "name")
            guard property?.lowercased() == "og:title",
                  let content = attributeValue(in: tag, name: "content") else {
                continue
            }
            return ContinuityText.cleanTitle(content)
        }
        return nil
    }

    private static func attributeValue(in tag: String, name: String) -> String? {
        let pattern = #"([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let range = NSRange(tag.startIndex..<tag.endIndex, in: tag)
        for match in regex.matches(in: tag, options: [], range: range) {
            guard let nameRange = Range(match.range(at: 1), in: tag),
                  String(tag[nameRange]).lowercased() == name.lowercased() else {
                continue
            }
            if match.range(at: 2).location != NSNotFound,
               let valueRange = Range(match.range(at: 2), in: tag) {
                return ContinuityHTML.decodeEntities(String(tag[valueRange]))
            }
            if match.range(at: 3).location != NSNotFound,
               let valueRange = Range(match.range(at: 3), in: tag) {
                return ContinuityHTML.decodeEntities(String(tag[valueRange]))
            }
        }
        return nil
    }
}

/// Minimal HTML entity decoder for OpenGraph metadata. Titles such as
/// `A &amp; B &#x1F600;` become plain JSON strings; nothing is injected into HTML.
enum ContinuityHTML {
    static func decodeEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var output = ""
        var index = input.startIndex
        while index < input.endIndex {
            guard input[index] == "&",
                  let semicolon = input[index...].firstIndex(of: ";") else {
                output.append(input[index])
                index = input.index(after: index)
                continue
            }
            let distance = input.distance(from: index, to: semicolon)
            guard distance > 1, distance <= 12 else {
                output.append(input[index])
                index = input.index(after: index)
                continue
            }
            let body = String(input[input.index(after: index)..<semicolon])
            if let decoded = decodeEntity(body) {
                output += decoded
                index = input.index(after: semicolon)
            } else {
                output.append(input[index])
                index = input.index(after: index)
            }
        }
        return output
    }

    private static func decodeEntity(_ body: String) -> String? {
        switch body.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        default: break
        }

        if body.lowercased().hasPrefix("#x") {
            let hex = String(body.dropFirst(2))
            guard let value = UInt32(hex, radix: 16),
                  let scalar = UnicodeScalar(value) else {
                return nil
            }
            var decoded = ""
            decoded.unicodeScalars.append(scalar)
            return decoded
        }

        if body.hasPrefix("#") {
            let decimal = String(body.dropFirst())
            guard let value = UInt32(decimal, radix: 10),
                  let scalar = UnicodeScalar(value) else {
                return nil
            }
            var decoded = ""
            decoded.unicodeScalars.append(scalar)
            return decoded
        }

        return nil
    }
}
