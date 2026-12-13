-- Performance & UI responsiveness regression suite for super-csv.nvim
package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local uv = vim.uv or vim.loop
local passed = 0
local failed = 0

local function assert_true(cond, msg)
  if cond then
    passed = passed + 1
  else
    failed = failed + 1
    print("  [FAIL] " .. tostring(msg))
  end
end

local function assert_eq(a, b, msg)
  if a == b then
    passed = passed + 1
  else
    failed = failed + 1
    print(string.format("  [FAIL] %s (got=%s, expected=%s)", tostring(msg), vim.inspect(a), vim.inspect(b)))
  end
end

print("=== Running super-csv.nvim Performance & UI Responsiveness Suite ===")

local super_csv = require("super-csv")
local sqlite = require("super-csv.engine.sqlite")
local parser = require("super-csv.engine.parser")
local json_engine = require("super-csv.engine.json")
local ascii_engine = require("super-csv.engine.ascii")
local viewport = require("super-csv.ui.viewport")
local modals = require("super-csv.ui.modals")

super_csv.setup({ auto_open = false })

-- 1. In-process FFI SQLite import spawns ZERO sqlite3 CLI subprocesses on < 2MB CSV
local emp_path = vim.fn.fnamemodify("examples/employees_saas.csv", ":p")
-- Remove any cached sqlite DB for a fresh import test
local st_emp = uv.fs_stat(emp_path)
local emp_db = sqlite.get_db_path(emp_path, st_emp.size, st_emp.mtime.sec)
pcall(os.remove, emp_db)

local orig_fn_system = vim.fn.system
local sqlite_cli_spawns = 0
vim.fn.system = function(cmd, ...)
  if type(cmd) == "table" and cmd[1] == "sqlite3" then
    sqlite_cli_spawns = sqlite_cli_spawns + 1
  end
  return orig_fn_system(cmd, ...)
end

local t_open = uv.hrtime()
local session = super_csv.open(emp_path)
local dt_open_ms = (uv.hrtime() - t_open) / 1e6
vim.fn.system = orig_fn_system

assert_true(session ~= nil, "opened employees_saas.csv")
assert_eq(session.sqlite_ready, true, "SQLite ready synchronously on < 2MB CSV")
if sqlite.is_ffi_available() then
  assert_eq(sqlite_cli_spawns, 0, "FFI in-process bulk insert spawns 0 sqlite3 subprocesses")
end
assert_true(dt_open_ms < 80, "fresh small CSV open + FFI SQLite import + render < 80ms (" .. string.format("%.2fms", dt_open_ms) .. ")")

-- 2. Cursor-only fast path benchmark & correctness (100 j/k/h/l moves inside visible page)
local t_nav = uv.hrtime()
for step = 1, 100 do
  session.cur_row = ((step - 1) % 10) + 1
  session.cur_col = ((step - 1) % math.min(5, session.num_cols)) + 1
  viewport.render(session)
end
local dt_nav_ms = (uv.hrtime() - t_nav) / 1e6
local per_frame_ms = dt_nav_ms / 100
assert_true(per_frame_ms < 3.0, "cursor-only fast path averages < 3.0ms/frame (" .. string.format("%.2fms/frame", per_frame_ms) .. ")")

-- Verify banner and cell inspector updated accurately on cursor fast path!
local buf_lines = vim.api.nvim_buf_get_lines(session.view_buf, 0, -1, false)
assert_true(buf_lines[1]:find("Row " .. session.cur_row, 1, true) ~= nil, "banner reflects updated cur_row on fast path")
local expected_coord = parser.col_to_excel(session.cur_col) .. tostring(session.cur_row)
assert_true(buf_lines[#buf_lines]:find("[" .. expected_coord .. "]", 1, true) ~= nil, "footer inspector reflects updated cell coord on fast path")

-- 3. Record Card horizontal fast path (moving cur_col on same row does not rewrite record_buf lines)
modals.toggle_record_card(session)
assert_true(session.record_buf ~= nil and vim.api.nvim_buf_is_valid(session.record_buf), "record card opened")
local tick_before = vim.api.nvim_buf_get_changedtick(session.record_buf)
session.cur_col = (session.cur_col % session.num_cols) + 1
viewport.render(session)
local tick_after = vim.api.nvim_buf_get_changedtick(session.record_buf)
assert_eq(tick_after, tick_before, "horizontal col move on same row does not rewrite record_buf")

-- 4. Resource cleanup on BufWipeout (closes SQLite handle & purges session tables)
local vbuf = session.view_buf
pcall(vim.api.nvim_buf_delete, vbuf, { force = true })
assert_eq(session.db, nil, "BufWipeout closes SQLite DB handle")
assert_eq(super_csv.sessions_by_buf[vbuf], nil, "BufWipeout purges sessions_by_buf")
assert_eq(super_csv.sessions_by_path[emp_path], nil, "BufWipeout purges sessions_by_path")

-- 5. Quoted RFC 4180 parser.parse_line benchmark (10,000 lines)
local sample_quoted = '"1001","Alice ""The Ace"" Smith","Engineering, Platform","[{\"id\":1,\"k\":\"v\"}]","99,500.00"'
local parsed_check = parser.parse_line(sample_quoted, ",")
assert_eq(parsed_check[2], 'Alice "The Ace" Smith', "run-sliced parse_line preserves escaped quotes")
assert_eq(parsed_check[3], "Engineering, Platform", "run-sliced parse_line preserves embedded commas")

local t_parse = uv.hrtime()
for _ = 1, 10000 do
  parser.parse_line(sample_quoted, ",")
end
local dt_parse_ms = (uv.hrtime() - t_parse) / 1e6
assert_true(dt_parse_ms < 100, "10,000 quoted RFC4180 parse_line calls < 100ms (" .. string.format("%.2fms", dt_parse_ms) .. ")")

-- 6. JSON comment stripper fast path on 10,000 lines without comments
local json_lines = { "[" }
for i = 1, 1000 do
  local comma = (i < 1000) and "," or ""
  table.insert(json_lines, string.format('  {"id": %d, "name": "item_%d", "price": %.2f}%s', i, i, i * 1.5, comma))
end
table.insert(json_lines, "]")
local big_json = table.concat(json_lines, "\n")
local t_json = uv.hrtime()
local parsed_json = json_engine.parse_json_text(big_json)
local dt_json_ms = (uv.hrtime() - t_json) / 1e6
assert_true(parsed_json ~= nil and #parsed_json.rows == 1000, "parsed 1,000-row JSON cleanly")
assert_true(dt_json_ms < 100, "1,000-row JSON comment-strip + flatten < 100ms (" .. string.format("%.2fms", dt_json_ms) .. ")")

-- 7. Streaming ascii.from_csv on 1,000,000-row CSV with max_rows = 5 (< 20ms instead of reading entire file)
local million_path = vim.fn.fnamemodify("examples/million_rows.csv", ":p")
if vim.fn.filereadable(million_path) == 1 then
  local t_asc = uv.hrtime()
  local tbl_str = ascii_engine.from_csv(million_path, { max_rows = 5, style = "ascii" })
  local dt_asc_ms = (uv.hrtime() - t_asc) / 1e6
  assert_true(type(tbl_str) == "string" and #tbl_str > 20, "streaming ascii.from_csv generated table from 1M-row file")
  assert_true(dt_asc_ms < 30, "streaming ascii.from_csv(million_rows.csv, max_rows=5) < 30ms (" .. string.format("%.2fms", dt_asc_ms) .. ")")
end

print(string.format(
  "[PERF] super-csv.nvim: fresh_open=%.2fms (0 sqlite3 procs) | 100x cursor_nav=%.2fms (%.2fms/frame) | 10k parse_line=%.2fms | 1k JSON=%.2fms",
  dt_open_ms,
  dt_nav_ms,
  per_frame_ms,
  dt_parse_ms,
  dt_json_ms
))
print(string.format("=== SuperCsv Performance Tests: %d passed, %d failed ===", passed, failed))
if failed > 0 then
  vim.cmd("cquit 1")
end
