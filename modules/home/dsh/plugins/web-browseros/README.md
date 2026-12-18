# @local/dsh-web-browseros

把 DSH 的 `web_search` / `web_fetch` 后端切到本机 BrowserOS neo 的 DSH 插件：
模型侧工具名、参数、结果卡片和超时仍由 `@deepseek-ai/dsh-tool-web` 管理，
本插件注册 `ctx.web` 的两个 `browseros` provider，并在工具批次结束后判断是否需要人工接管。

## 行为

- **Search**：通过 neo MCP 的 `run` 工具打开搜索页。先试 Google HTML，结果为空
  或失败时退回 DuckDuckGo HTML；每个结果裁剪标题与摘要后交给 `dsh-web` 截断。
- **Fetch**：在 neo 标签页里打开 URL，读取渲染后的页面 Markdown（`page.read()`），
  剥掉 neo 的 untrusted 内容包裹标记，按 `maxBodyChars` 截断并标注 `truncated`。
  仅接受 `http(s)` URL，拒绝带内嵌凭据的 URL。浏览器导航失败时可回退到匿名
  HTTP provider（`fetchFallbackHttp`，默认开启）。
- **验证识别**：搜索和抓取都识别 HTTP 401、登录页、双因素认证和人机验证。单独的
  HTTP 403 或空结果不会触发接管。遇到验证时不返回墙页正文，不做匿名 HTTP 回退。
  搜索继续尝试备用引擎，受阻的查询保留标记，不丢弃其他成功的结果。
- **并发**：`concurrency` 限制普通 MCP 操作的并发数。普通标签页用完关闭。命中验证时
  原标签页和所属 MCP session 留给本轮判断，释放工作槽位。原会话失效时禁止换会话重试。
- **超时**：`searchTimeoutMs`（默认 25s，覆盖全部搜索引擎）与 `fetchTimeoutMs`
  （默认 25s）控制在 DSH 默认 30s 工具超时内；超限抛 `WEB_BROWSEROS_TIMEOUT`。
- **Token 体积**：`maxBodyChars` 默认 40,000 字符，`snippetChars` 默认 320；可用
  `run` 的 `maxChars` 避免结果落到 output 文件；若仍溢出，会经 `read_output` 分块
  读回 `result.json`。

## 验证与登录

仅在遇到验证时，宿主用当前会话的模型和 provider 单独判断同批来源，消耗该模型额度，
无需配置其他模型或密钥。输入限于任务文字、受阻来源信息、近期成功网页结果的摘录。
网页文字按外部数据处理。验证页内容和接管链接不进入判断请求。

- **跳过**。证据足够时，模型必须给出本轮已有证据的编号。关闭对应页面，继续任务。
- **暂缓**。再给主模型一步查找其他资料，之后复核一次。同一受阻请求不会再次打开。
- **接管**。必读来源、重要资料缺失或判断失败时，DSH 在当前会话里发出带接管链接的提问。
  在原标签页完成操作后选“已完成，检查原页面”，或选“跳过，继续任务”。一次选择适用于卡片所列来源。

确认后仅在原标签页仍归本会话、地址与请求一致、响应成功且已无验证墙时读回内容。
Google 搜索页允许验证后新增 `sei` 和 `google_abuse` 参数，搜索词和其他条件必须保持一致。
普通网页仍按完整地址匹配。读回失败时说明具体原因并保留页面，结束本次接管。
取消、跳过或等待超时不会授权重新读取。
待处理页面只保存在当前进程中，服务重启后需要重新发起任务。子代理无法直接发问时向父代理报告。
这些规则只适用于本插件处理的 `web_search` 和 `web_fetch`，不改变直接操作浏览器的交接流程。

### Hermes 私聊接管

启用 `HERMES_DSH_HANDOFF` 的 Hermes Gateway 会把来自 Telegram 私聊的 `dsh_run_prompt`
和 `dsh_continue_session` 转成后台任务。watcher 默认每 20 秒检查一次，按原私聊、话题和
配置投递接管卡片。每批一张卡片，显示站点和数量，链接由所在机器的 `neo-takeover-url` 生成。
请在原标签页里完成验证，再在 Telegram 或 DSH Web 任选一端确认。首次有效答复会让另一端
失效，Telegram 在下一次轮询时同步状态。复查完成后卡片显示实际读回数量和失败原因。

网关通过 MCP 元数据签名，密钥在服务启动时写入私有运行目录，普通模型工具参数无法确认。
此机制依赖同一台机器上的可信进程，拥有同一系统用户权限的程序也能读取运行目录。
DSH 对仍在执行和结束后两分钟内的已绑定任务限制 `wait` 和 `continue` 的来源。
网关重启会丢失 watcher 和按钮状态。若 DSH 仍在等待，可从 DSH Web 回答。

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
- `lib/review.js` — 关联工具调用、批量判断、接管提问与复核。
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
| `reviewTimeoutMs` | `30000` | 单批模型判断的等待上限，单位毫秒 |
| `handoffTimeoutMs` | `300000` | 等待接管确认的上限，单位毫秒，不占用网页工具超时 |
