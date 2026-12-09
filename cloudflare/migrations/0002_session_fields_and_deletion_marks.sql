-- 已有部署从 0.1/0.2 升级：
--   wrangler d1 execute agent_memory_db --remote --file=cloudflare/migrations/0002_session_fields_and_deletion_marks.sql
-- 只需执行一次（重复执行 ALTER TABLE 会因列已存在而报错，可忽略）。

ALTER TABLE context_logs ADD COLUMN thread_id TEXT;
ALTER TABLE context_logs ADD COLUMN parent_session_id TEXT;
ALTER TABLE context_logs ADD COLUMN is_main_thread INTEGER NOT NULL DEFAULT 1;

CREATE TABLE IF NOT EXISTS deletion_marks (
  project_id TEXT NOT NULL,
  session_id TEXT NOT NULL DEFAULT '',
  deleted_up_to TEXT NOT NULL,
  PRIMARY KEY (project_id, session_id)
);

-- 说明：升级前已发生的删除没有记录水位线（旧数据无法可靠区分“删除项目”与“删除会话”），
-- 只对升级后发生的删除生效。
