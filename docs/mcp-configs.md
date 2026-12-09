# MCP 配置（ContextSync OSS）

ContextSync OSS 启动后，本机 MCP 端点默认为 `http://127.0.0.1:8766/mcp`（可通过环境变量 `CONTEXTSYNC_PORT` 修改，只接受本机回环连接）。

最省事的方式：打开 ContextSync OSS 设置 →“通用”→“接入 Agent”，选择 Agent 后点“拷贝配置”。

## Codex

`~/.codex/config.toml`：

```toml
[mcp_servers.contextsync]
url = "http://127.0.0.1:8766/mcp"
```

## Claude Code

```bash
claude mcp add --transport http contextsync http://127.0.0.1:8766/mcp
```

## Cursor

`~/.cursor/mcp.json`（全局）或项目内 `.cursor/mcp.json`：

```json
{ "mcpServers": { "contextsync": { "url": "http://127.0.0.1:8766/mcp" } } }
```

## Gemini CLI

`~/.gemini/settings.json` 或项目内 `.gemini/settings.json`：

```json
{ "mcpServers": { "contextsync": { "httpUrl": "http://127.0.0.1:8766/mcp" } } }
```

## GitHub Copilot（VS Code Agent 模式）

项目内 `.vscode/mcp.json`：

```json
{ "servers": { "contextsync": { "type": "http", "url": "http://127.0.0.1:8766/mcp" } } }
```

## opencode

`~/.config/opencode/opencode.json` 或项目根目录 `opencode.json`：

```json
{
  "$schema": "https://opencode.ai/config.json",
  "mcp": { "contextsync": { "type": "remote", "url": "http://127.0.0.1:8766/mcp", "enabled": true } }
}
```

## Amp

`~/.config/amp/settings.json`：

```json
{ "amp.mcpServers": { "contextsync": { "url": "http://127.0.0.1:8766/mcp" } } }
```

## Antigravity

`mcp_config.json`：

```json
{ "mcpServers": { "contextsync": { "serverUrl": "http://127.0.0.1:8766/mcp" } } }
```

## Pi

Pi 默认不内置 MCP 客户端，可在 设置 →“通用” 选择 Pi 拷贝 `AGENTS.md` 中的 `curl` 调用片段。

## 自检与未知客户端

- 调用 `sync_status` 可返回当前客户端的 `raw_client_name`、最终识别结果 `identified_agent`、命中规则来源 `match_source` 与当前云同步状态。
- 未识别的 `clientInfo.name` 会出现在菜单栏与设置 →“识别”页，支持一键归类或新建规则（排在内置规则之前）。
