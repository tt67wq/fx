-- 会话审计常用片段（2026-12-25 实测 0.19s / 25 万行）
-- 用法：duckdb -no-agent < scripts/snippets/duckdb-session-audit.sql
-- 改口径：INTERVAL 7 DAY 调时间窗；GROUP BY 可换 day（见下）
-- 注意：-no-agent 必须加（AI_AGENT 环境变量会触发 v2.0.1 的 agent 输出模式）
-- 引擎分类是脚本形态启发式，非配置真值；修复前旧会话会拉低 lua 成功率
WITH ev AS (
  SELECT * FROM read_json_auto(getenv('HOME') || '/.fx/sessions/v2/*/log.jsonl',
    format='newline_delimited', ignore_errors=true, maximum_object_size=104857600)
),
runs AS (
  SELECT data.call_id AS cid,
         json_extract_string(data.arguments_json, '$.script') AS script
  FROM ev WHERE type='tool_running' AND data.tool_name='codemode'
),
res AS (
  SELECT data.call_id AS cid, data.status AS status, ts
  FROM ev WHERE type='tool_result' AND data.call_id IN (SELECT cid FROM runs)
)
SELECT CASE WHEN starts_with(script,'local ') OR script LIKE '%tools.call(%' AND script NOT LIKE '%await %' THEN 'lua' ELSE 'js' END AS engine,
       sum(CASE WHEN status='success' THEN 1 ELSE 0 END) AS ok,
       sum(CASE WHEN status='failure' THEN 1 ELSE 0 END) AS err,
       round(100.0*sum(CASE WHEN status='success' THEN 1 ELSE 0 END)/count(*),1) AS ok_pct
FROM res JOIN runs USING (cid)
WHERE ts > epoch(now() - INTERVAL 7 DAY)*1000
GROUP BY 1;
-- 按天口径：SELECT strftime(to_timestamp(ts/1000),'%m-%d') AS day, ... GROUP BY 1,2
