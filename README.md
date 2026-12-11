# ContextSync OSS

Mac 上多 Agent 协作的控制中心（开源版）：让 Codex、Claude Code、Cursor、Gemini CLI、GitHub Copilot、opencode、Amp、Antigravity、Pi 等编程 Agent 共享同一份项目上下文——**授权与隐私、自动识别、实时交接**。

## 架构拆层

- `Sources/ContextSyncCore`：核心库（模型、SQLite 存储、MCP 服务、Agent 识别与自定义规则、同步授权策略、路径脱敏、云同步客户端、审计日志）。
- `Sources/ContextSyncApp`：macOS AppKit 菜单栏与设置窗口（通用、同步范围、识别、活动四标签）。
- `Tests/ContextSyncCoreTests`：核心单元测试与 MCP 端到端测试（全部使用临时目录数据库隔离运行）。
- `cloudflare/`：独立的 Cloudflare Worker + Durable Object + D1 云端同步服务。

## 与第一版完全隔离

- 默认监听地址：`http://127.0.0.1:8766/mcp`（可通过环境变量 `CONTEXTSYNC_PORT` 覆盖）
- Bundle Identifier：`dev.contextsync.oss`
- 数据目录：`~/Library/Application Support/ContextSyncOSS/`
- 钥匙串 Service：`dev.contextsync.oss.cloud`

## 本地运行与测试

```bash
swift test
swift build
swift run ContextSyncApp
```

打包独立 `.app`（输出至 `dist/ContextSyncOSS.app`）：

```bash
swift build -c release && ./scripts/build-app.sh
open dist/ContextSyncOSS.app
```

## 核心特性（第一迭代）

1. **授权与隐私 + 活动审计（`audit_log`）**
   - 本机读写始终可用；云端上传严格按 `Agent × 项目 × 会话` 授权执行，上传前自动去除本机绝对路径与本地 git remote。
   - 设置窗口新增 **活动** 页，记录本机写入、已上传（含目标 Worker）、拒绝上传原因与删除操作，并支持点开查看脱敏后实际上传的 JSON Payload。
2. **自动识别 + 未知客户端可见与一键归类（`unknown_clients`）**
   - 优先匹配 MCP `initialize` 传入的 `clientInfo.name`，自定义规则排在内置规则前。
   - 遇到未命中规则的客户端时记录到 `unknown_clients`，在菜单栏和设置 → **识别** 页提示“发现新的 Agent：xxx”，支持一键归类到已有 Agent 或新建规则。
3. **`sync_status` 自检返回**
   - 返回当前连接的原始 `clientInfo.name`、最终识别结果、匹配规则来源，以及目标 Worker 与有效云同步授权状态。

## Cloudflare 部署（关联 GitHub 自动部署）

仓库根目录与 `cloudflare/` 子目录均提供 Wrangler 4 配置，在 Cloudflare Dashboard 中无需手动填写 `database_id` 或预先执行建表 SQL：

1. 打开 **Cloudflare Dashboard → Workers & Pages → Create → Import a repository**，选择本 GitHub 仓库；
2. 构建配置保持默认即可（**Root directory** 用默认的 `/` 或填 `cloudflare` 均可，**Deploy command** 为 `npx wrangler deploy`）：
   - Wrangler 4 会自动绑定或创建名为 `contextsync_oss_db` 的 D1 数据库，并创建 `SyncRoom` Durable Object；
   - Worker 首次收到请求时会自动幂等初始化 `context_logs` 与 `deletion_marks` 表；
3. 部署完成后，在 Worker 的 **Settings → Variables and Secrets** 中添加 Secret `AUTH_TOKEN`；
4. 在 Mac 端 `ContextSync OSS` 设置 → **通用** → **云同步** 填入 `wss://<your-worker>.workers.dev/ws` 与 `AUTH_TOKEN`。

更多接入配置见 [docs/mcp-configs.md](docs/mcp-configs.md)，产品定位见 [docs/positioning.md](docs/positioning.md)。
