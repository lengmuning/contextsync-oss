# ContextSync OSS 架构说明

## 1. 模块拆层

```
contextsync-oss/
├── Sources/
│   ├── ContextSyncCore/     # 纯基础库（无 AppKit 依赖）：模型、SQLite、MCP、识别、授权、去路径、云同步、审计
│   └── ContextSyncApp/      # macOS AppKit 菜单栏与设置界面（通用、同步范围、识别、活动）
├── Tests/ContextSyncCoreTests/
├── cloudflare/              # 独立 Cloudflare Worker + Durable Object (SyncRoom) + D1
├── assets/                  # App 图标与菜单栏模板 SVG
└── scripts/                 # SVG 渲染与 .app 打包脚本
```

`ContextSyncCore` 与 UI 完全解耦，使得身份识别、权限评估、审计埋点、SQLite 水位线以及 MCP HTTP 服务均可脱离 App 窗口直接运行测试。

## 2. 身份识别与授权信任边界

1. **连接身份优先且不可被未归类自报冒充**：
   - MCP `initialize` 时记录客户端 `clientInfo.name` 与 `Mcp-Session-Id` 绑定。
   - 若 `clientInfo.name` 非空，必须命中自定义规则（`agent_rules`）或内置规则（`AgentName`）才视为 `isRecognized = true`。
   - **安全边界**：当 `clientInfo.name` 存在但未命中任何规则时，即使模型在工具参数里自报 `agent_name: "Claude"`，也绝不回退套用 `Claude` 的身份和云同步授权；`reportedAgentName` 仅作为诊断字段展示在 `unknown_clients` 与 `sync_status` 中，数据强制按 `localOnly` 保存。
   - 仅当连接未携带 `clientInfo.name`（如 Pi 通过 `curl` 无状态调用）时，才尝试匹配 `agent_name`。
2. **自定义规则优先与历史归并**：
   - 自定义规则排在内置规则之前执行（支持精确匹配、包含关键词、整词匹配）。
   - 用户在菜单栏或“识别”页将未知客户端归类后，同一事务内将该客户端此前遗留在 `sessions`、`audit_log`、`events` 中的记录归并到目标 Agent 名下（保持 `localOnly` 原状态，不静默补传旧数据）。

## 3. 审计与两阶段上传追踪（`audit_log`）

为避免“数据已发出但断连前尚未收到 ack，随后撤销授权导致审计只显示拒绝上传”的失真问题，云同步采用两阶段审计：

1. `write`：MCP `sync_push` 写入本机 SQLite 时记录（写明是加入待上传队列还是仅存本机）。
2. `upload_sent`：WebSocket 发出数据瞬间写入（附目标 Worker 地址、脱敏后的实际 Payload，并在 `events` / `deletion_outbox` 记录 `last_sent_at`）。
3. `upload`：收到云端 Worker `{ event_id, accepted: true }` 确认后写入。
4. `upload_denied`：授权未开启、参数不满足范围、云端明确拒绝，或发送后未确认期间撤销授权时写入；若 `wasEverSent == true`，明确标注“此前已向云端发送过该记录但未收到确认”。
5. `remote_received`：通过 HTTP 回填或 WebSocket 推送首次写入来自其它机器的事件时记录（重复回填自动忽略，不刷屏）。
6. `delete`：本机确认删除、云端确认执行删除或收到远端同步删除时记录。

## 4. 隐私脱敏与删除水位线

- **上传前脱敏（`ContextEvent.forUpload()`）**：剥离 `project_path`、剥离本地路径形式的 `repo_remote`、将 `files_changed` 转换为相对项目根路径（或 `~/` 相对路径）；机器标识采用随机生成的匿名 `machineID`。
- **删除水位线**：删除操作以发起时刻 `upTo` 为水位线（本地 `projects`/`sessions.deleted_up_to` 与云端 `deletion_marks`），离线重放不会误删新事件，迟到的旧事件也不会复活。

## 5. 与第一版隔离对照

| 隔离项 | 第一版 | ContextSync OSS |
| :--- | :--- | :--- |
| 默认 MCP 端口 | `8765` | `8766`（支持 `CONTEXTSYNC_PORT` 覆盖） |
| Bundle ID | `com.contextsync.app` | `dev.contextsync.oss` |
| 数据与锁目录 | `~/Library/Application Support/ContextSync/` | `~/Library/Application Support/ContextSyncOSS/` |
| 钥匙串 Service | `com.contextsync.app.cloud` | `dev.contextsync.oss.cloud` |
| UserDefaults 前缀 | `syncPolicies.v1` / `cloud.wsURL.v1` / `machineID.v1` | `oss.syncPolicies.v1` / `oss.cloud.wsURL.v1` / `oss.machineID.v1` |
| 测试隔离 | 临时目录 `SQLiteStore(path:)` | 临时目录 `SQLiteStore(path:)` + 独立 `UserDefaults(suiteName:)` |
