import Foundation

/// 各 Agent 接入本机 MCP 服务的配置片段，以及粘贴位置说明。
/// 各客户端的配置格式可能随版本变化，说明里注明“以当前版本文档为准”的项尤其需要核对。
public enum AgentSetup {
    public struct Snippet: Sendable, Equatable {
        public let text: String
        public let hint: String

        public init(text: String, hint: String) {
            self.text = text
            self.hint = hint
        }
    }

    public static func snippet(for agent: String, endpoint url: String) -> Snippet {
        switch agent {
        case "Codex":
            return Snippet(
                text: "[mcp_servers.contextsync]\nurl = \"\(url)\"\n",
                hint: "粘贴到 ~/.codex/config.toml。"
            )
        case "Claude":
            return Snippet(
                text: "claude mcp add --transport http contextsync \(url)",
                hint: "在终端运行这条命令（Claude Code）。"
            )
        case "Antigravity":
            return Snippet(
                text: json(["mcpServers": ["contextsync": ["serverUrl": url]]]),
                hint: "在 Antigravity 的 MCP 服务器设置中打开原始配置（mcp_config.json）合并进去；字段名以当前版本为准。"
            )
        case "Cursor":
            return Snippet(
                text: json(["mcpServers": ["contextsync": ["url": url]]]),
                hint: "合并到 ~/.cursor/mcp.json（全局），或项目内的 .cursor/mcp.json。"
            )
        case "Gemini CLI":
            return Snippet(
                text: json(["mcpServers": ["contextsync": ["httpUrl": url]]]),
                hint: "合并到 ~/.gemini/settings.json，或项目内的 .gemini/settings.json。"
            )
        case "GitHub Copilot":
            return Snippet(
                text: json(["servers": ["contextsync": ["type": "http", "url": url]]]),
                hint: "粘贴到项目内的 .vscode/mcp.json（或命令面板“MCP: Add Server”），并在 Copilot Chat 中切换到 Agent 模式。"
            )
        case "opencode":
            return Snippet(
                text: json(["$schema": "https://opencode.ai/config.json", "mcp": ["contextsync": ["type": "remote", "url": url, "enabled": true]]]),
                hint: "合并到 ~/.config/opencode/opencode.json，或项目根目录的 opencode.json。"
            )
        case "Amp":
            return Snippet(
                text: json(["amp.mcpServers": ["contextsync": ["url": url]]]),
                hint: "合并到 ~/.config/amp/settings.json（在 VS Code 中使用 Amp 时为编辑器的 settings.json）；以当前版本文档为准。"
            )
        case "Pi":
            return Snippet(
                text: piInstructions(url),
                hint: "Pi 默认不内置 MCP 客户端：把这段说明粘贴到项目的 AGENTS.md，Pi 会用 curl 直接调用 ContextSync OSS。"
            )
        default:
            return Snippet(
                text: json(["mcpServers": ["contextsync": ["url": url]]]),
                hint: "在 \(agent) 的 MCP 设置中添加端点 \(url)（通用 Streamable HTTP JSON 配置参考）。"
            )
        }
    }

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text + "\n"
    }

    /// 给不支持 MCP 的 Agent 用：通过 curl 发送 JSON-RPC 请求。agent_name 设为 "pi" 以便识别。
    private static func piInstructions(_ url: String) -> String {
        #"""
        ## ContextSync（跨 Agent 共享上下文）

        开始修改代码或回答项目相关问题前，先读取其它 Agent 的最近进展：

        ```bash
        curl -s \#(url) -H 'Content-Type: application/json' \
          -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"sync_pull","arguments":{"agent_name":"pi","project_path":"'"$PWD"'"}}}'
        ```

        完成有意义的修改或决策后，写入进展（保持外层单引号，防止反引号与 `$` 被 shell 执行；内容中的双引号、反斜杠按 JSON 转义，单引号写成 \u0027）：

        ```bash
        curl -s \#(url) -H 'Content-Type: application/json' \
          -d '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"sync_push","arguments":{"agent_name":"pi","project_path":"'"$PWD"'","summary":"<做了什么>","next_steps":"<下一步>"}}}'
        ```

        """#
    }
}
