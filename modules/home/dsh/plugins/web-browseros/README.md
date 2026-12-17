# @local/dsh-web-browseros

把 DSH 的 `web_search` / `web_fetch` 后端切到本机 BrowserOS neo 的 DSH 插件：
模型侧工具名、参数、结果卡片和超时仍由 `@deepseek-ai/dsh-tool-web` 管理，
本插件只注册 `ctx.web` 的 `browseros` search provider 与 fetch provider。

## 行为

- **Search**：通过 neo MCP 的 `run` 工具打开搜索页。先试 Google HTML，结果为空
  或失败时退回 DuckDuckGo HTML；每个结果裁剪标题与摘要后交给 `dsh-web` 截断。
- **Fetch**：在 neo 标签页里打开 URL，读取渲染后的页面 Markdown（`page.read()`），
  剥掉 neo 的 untrusted 内容包裹标记，按 `maxBodyChars` 截断并标注 `truncated`。
  仅接受 `http(s)` URL，拒绝带内嵌凭据的 URL。浏览器导航失败时可回退到匿名
  HTTP provider（`fetchFallbackHttp`，默认开启）。
- **登录/验证墙交接**：fetch 命中登录页（HTTP 401、登录 URL/标题、可见密码表单、
  短页面的“请先登录”提示、2FA）或人机验证（Cloudflare 挑战、CAPTCHA）时，不返回
  墙页文本、也不回退匿名 HTTP，而是抛 `WEB_BROWSEROS_AUTH_REQUIRED`。错误消息带上
  本机 `neo-takeover-url` 输出的接管链接与“登录后回复已登录再重试”的指令，走与
  browser-neo 相同的非阻塞登录交接流程；`takeoverCommand` 可改获取链接的命令。
- **并发**：`concurrency` 个独立 MCP session 组成 worker 池；每个操作新建标签页并在
  `finally` 关闭，不保留常驻页面。MCP session 过期（404）会重新初始化并重试一次。
- **超时**：`searchTimeoutMs`（默认 25s，覆盖全部搜索引擎）与 `fetchTimeoutMs`
  （默认 25s）控制在 DSH 默认 30s 工具超时内；超限抛 `WEB_BROWSEROS_TIMEOUT`。
- **Token 体积**：`maxBodyChars` 默认 40,000 字符，`snippetChars` 默认 320；可用
  `run` 的 `maxChars` 避免结果落到 output 文件；若仍溢出，会经 `read_output` 分块
  读回 `result.json`。

## Web UI 开关

客户端半区在 Settings 增加 `BrowserOS neo 网页工具` 小节（`settings.section`），
只有一个开关，原子地写 `web` 命名空间的两个字段：

- 开：`searchProvider = browseros`、`fetchProvider = browseros`
- 关：`searchProvider = deepseek-route`、`fetchProvider = http`

写的是显式 provider id 而非清空字段：本 bundle 的 composition patch 把 `web` 行
的 base 设成 `browseros`，清空会回到 base 而不是默认 provider。切换立即生效（下一次
`web_search` / `web_fetch` 调用起），不需要重启。官方 `Web search and fetch` 设置页
仍可见并单独选择 provider；若那里只切了其中一个，本小节会显示“混合模式”。

## Nix 接入

`pkgs/dsh-local/default.nix` 的 `webBrowseros` 把它打成 dsh bundle，并排在
`webSearchRoute` 之后加入 `webBundles`（只进 web profile）。bundle patch 插入
`web-browseros` 行，并把 `web` 行的 composition 默认设为 `browseros`；关闭或禁用
该 bundle 时 `web-search-route` 的默认 `deepseek-route` / `http` 重新生效。

## 文件

- `lib/index.js` — host 半区：MCP 客户端、worker 池、两个 provider 与 `run` 脚本。
- `lib/client.js` — 浏览器半区：`settings.section` 开关（单文件
  `window.__ModuleLoader__.load` 产物，仅依赖 `react`）。
- `test.mjs` — 假 MCP server + 本地 HTTP server 的回归测试，不访问外部网络。

## 配置项（bundle patch 的 `config`）

| 字段 | 默认 | 说明 |
|---|---|---|
| `endpoint` | `http://127.0.0.1:9010/mcp` | neo Streamable HTTP MCP 端点 |
| `concurrency` | `2` | 并发 MCP session 数（1–4） |
| `searchTimeoutMs` | `25000` | 单次搜索总预算 |
| `fetchTimeoutMs` | `25000` | 单次浏览器抓取预算 |
| `maxBodyChars` | `40000` | 单次 fetch 返回的最大字符数 |
| `snippetChars` | `320` | 单条搜索结果摘要最大字符数 |
| `fetchFallbackHttp` | `true` | 浏览器失败时回退匿名 HTTP 抓取 |
| `takeoverCommand` | `neo-takeover-url` | 输出本机 BrowserOS neo 接管链接的命令（登录墙交接用） |
