import AppKit

/// 每个 Agent 的图标：本机 App 图标 > 官网缓存图标 > 内置圆角方块备用图标。
@MainActor
enum AgentStyle {
    private struct Spec {
        var bundleIDs: [String] = []
        var appNames: [String] = []
        var symbol: String?
        var text: String?
        var color: NSColor
    }

    private static let specs: [String: Spec] = [
        "Codex": Spec(bundleIDs: ["com.openai.codex", "com.openai.chat"], symbol: "terminal", color: NSColor(white: 0.12, alpha: 1)),
        "Claude": Spec(bundleIDs: ["com.anthropic.claudefordesktop", "com.anthropic.claude-code"], symbol: "text.bubble", color: .systemOrange),
        "Antigravity": Spec(bundleIDs: ["com.google.antigravity"], appNames: ["Antigravity"], symbol: "sparkles", color: .systemPurple),
        "Cursor": Spec(bundleIDs: ["com.todesktop.230313mzl4w4u92"], appNames: ["Cursor"], symbol: "cursorarrow.rays", color: NSColor(white: 0.2, alpha: 1)),
        "Gemini CLI": Spec(symbol: "sparkle", color: .systemBlue),
        "GitHub Copilot": Spec(symbol: "chevron.left.forwardslash.chevron.right", color: .systemIndigo),
        "opencode": Spec(appNames: ["OpenCode", "opencode"], symbol: "curlybraces", color: .systemTeal),
        "Amp": Spec(symbol: "bolt.fill", color: .systemRed),
        "Pi": Spec(text: "π", color: .systemGreen)
    ]
    private static var appIconCache: [String: NSImage?] = [:]
    private static var remoteIconCache: [String: NSImage?] = [:]

    static func invalidateRemoteIcons() { remoteIconCache.removeAll() }

    private static func remoteIcon(for agent: String) -> NSImage? {
        if let cached = remoteIconCache[agent] { return cached }
        let image = RemoteAgentIcons.cachedFile(for: agent).flatMap { NSImage(contentsOf: $0) }
        remoteIconCache[agent] = image
        return image
    }

    static func appIcon(for agent: String) -> NSImage? {
        if let cached = appIconCache[agent] { return cached }
        guard let spec = specs[agent] else { return nil }
        let workspace = NSWorkspace.shared
        let byID = spec.bundleIDs.lazy.compactMap { workspace.urlForApplication(withBundleIdentifier: $0) }.first
        let byName = byID == nil ? findApp(named: spec.appNames) : nil
        let icon = (byID ?? byName).map { workspace.icon(forFile: $0.path) }
        appIconCache[agent] = icon
        return icon
    }

    private static func findApp(named names: [String]) -> URL? {
        let folders = FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        for folder in folders {
            for name in names {
                let url = folder.appendingPathComponent("\(name).app")
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
        }
        return nil
    }

    static func image(for agent: String, size: CGFloat = 20) -> NSImage? {
        if let icon = appIcon(for: agent)?.copy() as? NSImage {
            icon.size = NSSize(width: size, height: size)
            icon.accessibilityDescription = agent
            return icon
        }
        if let remote = remoteIcon(for: agent), let style = RemoteAgentIcons.sources[agent]?.style {
            return remoteTile(remote, style: style, agent: agent, size: size)
        }
        return fallbackTile(for: agent, size: size)
    }

    private static func remoteTile(_ source: NSImage, style: RemoteAgentIcons.Style, agent: String, size: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { bounds in
            let body = bounds.insetBy(dx: bounds.width * 0.1, dy: bounds.height * 0.1)
            let path = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.height * 0.225)
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            NSGraphicsContext.current?.imageInterpolation = .high
            switch style {
            case .tile:
                let s = source.size
                let scale = max(body.width / max(s.width, 1), body.height / max(s.height, 1))
                let w = s.width * scale, h = s.height * scale
                source.draw(in: NSRect(x: body.midX - w / 2, y: body.midY - h / 2, width: w, height: h))
            case .glyph:
                NSColor.white.setFill()
                body.fill()
                let s = source.size
                let box = body.width * 0.62
                let scale = min(box / max(s.width, 1), box / max(s.height, 1))
                let w = s.width * scale, h = s.height * scale
                source.draw(in: NSRect(x: body.midX - w / 2, y: body.midY - h / 2, width: w, height: h))
            }
            NSGraphicsContext.restoreGraphicsState()
            NSColor(white: 0.5, alpha: 0.25).setStroke()
            path.lineWidth = max(0.5, bounds.width / 48)
            path.stroke()
            return true
        }
        image.accessibilityDescription = agent
        return image
    }

    private static func fallbackTile(for agent: String, size: CGFloat) -> NSImage {
        let customInitial = agent.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0).uppercased() }
        let spec = specs[agent] ?? Spec(symbol: customInitial == nil ? "person.crop.circle" : nil, text: customInitial, color: .systemCyan)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { bounds in
            let body = bounds.insetBy(dx: bounds.width * 0.1, dy: bounds.height * 0.1)
            let path = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.height * 0.225)
            let base = spec.color.usingColorSpace(.sRGB) ?? spec.color
            NSGradient(starting: base.blended(withFraction: 0.18, of: .white) ?? base, ending: base)?.draw(in: path, angle: -90)
            NSColor(white: 1, alpha: 0.18).setStroke()
            path.lineWidth = max(0.5, bounds.width / 48)
            path.stroke()

            if let symbolName = spec.symbol,
               let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: body.height * 0.5, weight: .semibold).applying(.init(paletteColors: [.white]))) {
                let s = symbol.size
                symbol.draw(in: NSRect(x: body.midX - s.width / 2, y: body.midY - s.height / 2, width: s.width, height: s.height))
            } else if let text = spec.text {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: body.height * 0.56, weight: .semibold),
                    .foregroundColor: NSColor.white
                ]
                let s = (text as NSString).size(withAttributes: attributes)
                (text as NSString).draw(at: NSPoint(x: body.midX - s.width / 2, y: body.midY - s.height / 2), withAttributes: attributes)
            }
            return true
        }
        image.accessibilityDescription = agent
        return image
    }
}
