-- 全新部署使用本文件；已有部署请执行 migrations/ 下的迁移脚本。
CREATE TABLE IF NOT EXISTS context_logs (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  event_id TEXT NOT NULL UNIQUE,
  project_id TEXT NOT NULL,
  machine_id TEXT NOT NULL,
  agent_name TEXT NOT NULL,
  session_id TEXT,
  thread_id TEXT,
  parent_session_id TEXT,
  is_main_thread INTEGER NOT NULL DEFAULT 1,
  repo_remote TEXT,
  branch TEXT,
  commit_sha TEXT,
  summary TEXT NOT NULL,
  files_changed TEXT NOT NULL DEFAULT '[]',
  next_steps TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  deleted_at TEXT,
  deleted_by TEXT
);
CREATE INDEX IF NOT EXISTS idx_context_project_id ON context_logs(project_id, id DESC);

-- 删除水位线：session_id 为 '' 表示整个项目。
-- 早于（含）deleted_up_to 的事件已被删除，迟到的同时间段事件不会再写入。
CREATE TABLE IF NOT EXISTS deletion_marks (
  project_id TEXT NOT NULL,
  session_id TEXT NOT NULL DEFAULT '',
  deleted_up_to TEXT NOT NULL,
  PRIMARY KEY (project_id, session_id)
);
