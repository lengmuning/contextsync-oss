import AppKit
import ContextSyncCore

/// 从各 Agent 官网获取官方图标并缓存在 ~/Library/Application Support/ContextSyncOSS/AgentIcons/。
enum RemoteAgentIcons {
    enum Style: Sendable {
        case tile
        case glyph
    }

    struct Source: Sendable {
        var page: String?
        var direct: String?
        var style: Style
    }

    static let sources: [String: Source] = [
        "Cursor": Source(page: "https://cursor.com", style: .tile),
        "Gemini CLI": Source(page: "https://geminicli.com", style: .tile),
        "GitHub Copilot": Source(direct: "https://unpkg.com/@primer/octicons@19.15.0/build/svg/copilot-24.svg", style: .glyph),
        "opencode": Source(page: "https://opencode.ai", style: .tile),
        "Amp": Source(page: "https://ampcode.com", style: .tile),
        "Pi": Source(page: "https://pi.dev", style: .glyph)
    ]

    static let didUpdate = Notification.Name("ContextSyncOSS.agentIconsDidUpdate")

    private static let refreshInterval: TimeInterval = 30 * 24 * 3600
    private static let maxBytes = 2 << 20
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.httpAdditionalHeaders = ["User-Agent": "ContextSyncOSS (macOS; icon fetcher)"]
        return URLSession(configuration: configuration)
    }()

    static var directory: URL {
        AppConstants.applicationSupportDirectory.appendingPathComponent("AgentIcons", isDirectory: true)
    }

    private static func slug(_ agent: String) -> String {
        agent.lowercased().replacingOccurrences(of: " ", with: "-")
    }

    static func cachedFile(for agent: String) -> URL? {
        let prefix = slug(agent) + "."
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.lastPathComponent.hasPrefix(prefix) }
    }

    @MainActor
    static func refreshIfNeeded() {
        for (agent, source) in sources {
            if AgentStyle.appIcon(for: agent) != nil { continue }
            if let file = cachedFile(for: agent),
               let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               Date().timeIntervalSince(modified) < refreshInterval {
                continue
            }
            Task.detached(priority: .utility) { await fetch(agent: agent, source: source) }
        }
    }

    private static func fetch(agent: String, source: Source) async {
        do {
            let iconURL: URL
            if let direct = source.direct, let url = URL(string: direct) {
                iconURL = url
            } else if let page = source.page, let url = URL(string: page) {
                iconURL = try await resolveIcon(page: url)
            } else {
                return
            }
            guard iconURL.scheme?.lowercased() == "https" else { return }
            let (data, response) = try await session.data(from: iconURL)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  !data.isEmpty, data.count <= maxBytes,
                  let image = NSImage(data: data), image.size.width > 0 else { return }
            let ext = fileExtension(for: iconURL, mimeType: http.mimeType)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let old = cachedFile(for: agent) { try? FileManager.default.removeItem(at: old) }
            try data.write(to: directory.appendingPathComponent("\(slug(agent)).\(ext)"), options: .atomic)
            await MainActor.run { NotificationCenter.default.post(name: didUpdate, object: agent) }
        } catch {
            // 保留旧缓存或备用图标
        }
    }

    private static func resolveIcon(page: URL) async throws -> URL {
        let (data, response) = try await session.data(from: page)
        let base = response.url ?? page
        let html = String(decoding: data.prefix(512 * 1024), as: UTF8.self)
        let fallback = URL(string: "/apple-touch-icon.png", relativeTo: base)!.absoluteURL

        guard let linkRegex = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: [.caseInsensitive]) else { return fallback }
        func attribute(_ name: String, in tag: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: "\\b\(name)\\s*=\\s*([\"'])(.*?)\\1", options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
                  let range = Range(match.range(at: 2), in: tag) else { return nil }
            return String(tag[range])
        }

        var best: (score: Int, url: URL)?
        for match in linkRegex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            let tag = String(html[range])
            guard let rel = attribute("rel", in: tag)?.lowercased(), rel.contains("icon"), !rel.contains("mask-icon"),
                  let href = attribute("href", in: tag), let url = URL(string: href, relativeTo: base)?.absoluteURL,
                  url.scheme?.lowercased() == "https" else { continue }
            if attribute("media", in: tag)?.lowercased().contains("dark") == true { continue }
            let size = attribute("sizes", in: tag).flatMap { Int($0.lowercased().split(separator: "x").first ?? "") } ?? 0
            let path = url.path.lowercased()
            var score: Int
            if rel.contains("apple-touch-icon") { score = 2000 + size }
            else if path.hasSuffix(".svg") || attribute("type", in: tag)?.contains("svg") == true { score = 1500 }
            else if path.hasSuffix(".ico") { score = 10 }
            else { score = 100 + size }
            if score > (best?.score ?? -1) { best = (score, url) }
        }
        return best?.url ?? fallback
    }

    private static func fileExtension(for url: URL, mimeType: String?) -> String {
        switch mimeType?.lowercased() {
        case "image/svg+xml": return "svg"
        case "image/png": return "png"
        case "image/x-icon", "image/vnd.microsoft.icon": return "ico"
        case "image/jpeg": return "jpg"
        case "image/webp": return "webp"
        default:
            let ext = url.pathExtension.lowercased()
            return ext.isEmpty ? "png" : ext
        }
    }
}
