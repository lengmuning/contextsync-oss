import Foundation
import CryptoKit

public enum ProjectIdentity {
    /// 解析项目身份。优先级：显式 project_id > .contextsync/project.json > 归一化后的 origin 远程地址 > 本地路径。
    /// project_path 可以是仓库内任意子目录，会向上查找仓库根目录。
    public static func resolve(projectPath: String?, requestedID: String?) -> (id: String, path: String?, remote: String?) {
        let given = projectPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
        let root = given.flatMap(projectRoot(from:)) ?? given
        let remote = root.flatMap(originRemote(at:))
        if let requestedID, !requestedID.isEmpty { return (requestedID, root, remote) }
        if let root, let configured = configuredID(at: root) { return (configured, root, remote) }
        if let remote { return ("git-\(digest("remote:\(remote)"))", root, remote) }
        return ("local-\(digest("path:\(root ?? "unbound")"))", root, nil)
    }

    /// 把同一仓库的不同写法归一化为 host/owner/repo，使 ssh 与 https 远程在不同机器上得到相同 ID：
    /// git@github.com:A/B.git、https://github.com/A/B、ssh://git@github.com:22/A/B.git → github.com/a/b
    public static func normalizeRemote(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = value.range(of: "://") {
            value = String(value[scheme.upperBound...])
            let slash = value.firstIndex(of: "/") ?? value.endIndex
            var host = String(value[..<slash])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
            if let colon = host.lastIndex(of: ":") { host = String(host[..<colon]) }
            value = host + value[slash...]
        } else if !value.hasPrefix("/"), let colon = value.firstIndex(of: ":") {
            var host = String(value[..<colon])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
            value = host + "/" + value[value.index(after: colon)...]
        }
        value = value.lowercased()
        while value.hasSuffix("/") { value.removeLast() }
        if value.hasSuffix(".git") { value.removeLast(4) }
        return value
    }

    private static func digest(_ text: String) -> String {
        String(SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(24))
    }

    private static func projectRoot(from path: String) -> String? {
        let fm = FileManager.default
        var current = URL(fileURLWithPath: path)
        while true {
            if fm.fileExists(atPath: current.appendingPathComponent(".contextsync/project.json").path)
                || fm.fileExists(atPath: current.appendingPathComponent(".git").path) {
                return current.path
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return nil }
            current = parent
        }
    }

    private static func configuredID(at path: String) -> String? {
        let file = URL(fileURLWithPath: path).appendingPathComponent(".contextsync/project.json")
        guard let data = try? Data(contentsOf: file), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["project_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 找到 git 配置文件，兼容 worktree / submodule（.git 是指向真实 gitdir 的文件）。
    private static func gitConfig(at root: String) -> URL? {
        let dotGit = URL(fileURLWithPath: root).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue { return dotGit.appendingPathComponent("config") }
        guard let text = try? String(contentsOf: dotGit, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let gitDir = raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : URL(fileURLWithPath: root).appendingPathComponent(raw)
        if let common = try? String(contentsOf: gitDir.appendingPathComponent("commondir"), encoding: .utf8) {
            let commonPath = common.trimmingCharacters(in: .whitespacesAndNewlines)
            let commonDir = commonPath.hasPrefix("/") ? URL(fileURLWithPath: commonPath) : gitDir.appendingPathComponent(commonPath)
            return commonDir.standardizedFileURL.appendingPathComponent("config")
        }
        return gitDir.appendingPathComponent("config")
    }

    /// 读取 [remote "origin"] 的 url；没有 origin 时退回第一个 remote。
    private static func originRemote(at root: String) -> String? {
        guard let config = gitConfig(at: root), let text = try? String(contentsOf: config, encoding: .utf8) else { return nil }
        var section = ""
        var origin: String?
        var first: String?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { section = line.lowercased(); continue }
            guard section.hasPrefix("[remote "), let eq = line.firstIndex(of: "=") else { continue }
            guard line[..<eq].trimmingCharacters(in: .whitespaces).lowercased() == "url" else { continue }
            let url = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if section == "[remote \"origin\"]" { origin = origin ?? url } else { first = first ?? url }
        }
        return (origin ?? first).map(normalizeRemote)
    }
}
