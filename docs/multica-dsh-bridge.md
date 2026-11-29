---
name: multica-dsh-bridge
description: 用于维护 multica 的 DSH runtime 桥——把 multica 的 stdio JSONL 协议翻译成对常驻 dsh-web host 的 remote RPC，使 multica 任务复用已在运行的 host 而不是每任务另起一个 dsh 进程。
---

# Multica ↔ DSH：web host 桥

当用户要求“让 multica 用我已经在跑的 dsh”、“multica 为什么又起了一个 dsh 进程”、
“multica 的 dsh 任务能不能在 web UI 里看到”时，使用此技能。

## 问题

multica 的 runtime 契约是「stdio 子进程 + JSONL」：daemon 执行
`dsh --profile multica --probe|--list-models|--stdio`，协议由 dsh 进程内的
`@multica-ai/dsh-runtime` 应答。这个形态有两个后果：

1. 每个任务都要完整组装一次 profile（实测 5.7–6.6s 首帧）。
2. 它与常驻的 `dsh-web`（`--profile nix-web`，3080）是**两个互不相干的进程**：
   任务不出现在 web UI / `dsh-tui-remote` 里，也不能被接管。

传输层对不上是根因：web host 对外是 HTTP/WS（`dsh-tui-remote` 连的就是它），
没有 stdio 入口；runtime 也没有 attach 到远程会话的传输层。

## 方案

一个独立进程顶替 `dsh` 这个可执行文件（`MULTICA_DSH_PATH`），两端翻译：

```
multica daemon
   │  spawn  <bridge> --profile multica --probe / --list-models / --stdio
   ▼
dsh-multica-bridge（Node，零第三方依赖）
   ├─ 上行：multica JSONL（execute / cancel）
   └─ 下行：connectRemote(http://127.0.0.1:3080) → session.create / prompt / cancel / session-follow
```

于是「一个 multica 任务 = 一个 host 会话」：任务出现在 web UI 与 `dsh-tui-remote`
里，模型表、MCP、权限全部来自 host 那套 profile，不再有第二份配置。

### 为什么复用 dsh-tui-remote 的模块

`dsh-tui-remote` 的 `remote/*.js` 本来就从「连接到的那个安装」动态加载客户端
（`dsh-client-connection` / `dsh-api-gateway` / `typert`），协议半边永远与 host 同源。
桥直接 import 它们（路径由 `DSH_TUI_REMOTE_TREE` 注入），不复刻一份 RPC 客户端。

## 两个硬约束

1. **可执行文件名必须是 `dsh`**。daemon 用 basename 识别 agent；名字不对时
   dsh 会被整条跳过（agents 列表里根本没有它），不报错。
   因此 nix 里额外产出一个只含 `bin/dsh` 软链的目录
   （`dsh-multica-bridge-as-dsh`），`MULTICA_DSH_PATH` 指向它的 `bin/dsh`。
2. **host 必须在跑**。桥不自己起 host；`dsh-web` 挂了任务即失败（daemon 会重试）。
   需要回退时把 `MULTICA_DSH_PATH` 去掉即可回到 `dsh --profile multica --stdio`。

## 协议映射

| multica 帧 | 来源 |
|---|---|
| `probe` | 常量应答，不连 host |
| `models` | host 的 `session/modelCatalog`（与 TUI 里看到的一致） |
| `ready` | 常量 + capabilities |
| `session` | `session.create` 返回的 host sessionId；resume 时回显入参 |
| `text` / `thinking` / `usage` | `session/follow` 的 `assistant/message` 事件 |
| `tool_call` / `tool_result` | 同上的 `tool/call`、`tool/result` |
| `result` | `turn/end` 的 reason（completed / aborted / error / max-tokens） |
| cancel 命令 | `session.cancel` |

## 代码位置

1. `pkgs/dsh-multica-bridge/bridge.mjs`：协议翻译，唯一实现处。
2. `pkgs/dsh-multica-bridge/default.nix`：wrapper，注入 `DSH_HOST_PACKAGE`、
   `DSH_TUI_REMOTE_TREE`、`DSH_BRIDGE_DSH_VERSION`。
3. `modules/home/dsh/default.nix`：产出桥、`-as-dsh` 目录，并以 readOnly 选项
   `modules.dsh.multicaBridge` 暴露。
4. `modules/home/multica/default.nix`：daemon 单元的 `MULTICA_DSH_PATH`。

## 验证

```bash
b=$(systemctl --user show multica-daemon -p Environment | tr ' ' '\n' | sed -n 's/^MULTICA_DSH_PATH=//p')
"$b" --version                     # 应输出 host dsh 的版本
"$b" --profile multica --probe     # {"v":1,"type":"probe",...}
"$b" --list-models | head -c 200   # {"v":1,"type":"models",...}
printf '%s\n' '{"v":1,"type":"execute","request_id":"t1","cwd":"/tmp","prompt":"只回复两个字：收到"}' \
  | "$b" --profile multica --stdio  # ready → session → text → usage → result
```

daemon 侧看注册用的路径：

```bash
journalctl --user -u multica-daemon -n 200 --no-pager | grep -E "version detected|registered runtime"
```

`path=` 应指向 `…-dsh-multica-bridge-as-dsh/bin/dsh`。

## 已知边界

1. `mcp_servers` 参数被忽略：MCP 由 host profile 提供，任务不额外注入。
2. `model` / `reasoning_effort` 被忽略：沿用 host 会话的默认选择。
3. resume 依赖 host 侧 sessionId 仍然存在；跨 host 重启后可能失效，此时
   `result.resume_rejected` 为 false 但状态是 failed。
4. 模型表有单帧上限：multica daemon 用单行 JSONL 读 `--list-models`，实测
   （0.8.2）62.8 KB 的帧能解析，71.8 KB 的帧会被静默丢弃——UI 报
   `dsh returned an empty model catalog`，daemon 日志里没有报错。dsh host 的
   provider 表有上千个模型（原样输出约 120 KB），所以桥在输出前做预算裁剪：
   `MULTICA_DSH_BRIDGE_MAX_CATALOG_BYTES`（默认 48 KiB），默认模型优先，
   其余按 provider 轮转各取一个。被裁掉的模型仍可在 UI 里手填 ID。
   校验：
   ```bash
   <bridge>/bin/dsh --profile multica --list-models | wc -c   # 应 < 65536
   ```

5. multica 0.11 起任务凭据是 task-scoped 的 `mat_` token，桥把任务挂到常驻 host 的
   会话里执行，host 进程 env 是启动时那份，拿不到每个任务的 `mat_`；agent 在任务里
   执行 `multica` 命令会报 “agent execution context requires MULTICA_TOKEN to be a
   task-scoped mat_ token”。现在的分流 shim（`modules/home/dsh` 的
   `multicaRuntimeShim`）按子命令拆开：`--list-models` 仍走桥（host 模型表 + 48 KiB
   裁剪），`--stdio` 走 stdio 代理（见下一节），其余（`--probe` / `--version`）走原生
   dsh —— 每个任务一个进程，`mat_`、cwd 都是任务级的。代价：任务不再出现在 dsh-web
   UI 里，首帧慢 5–6 秒。

## worktree 模式下的续聊（stdio 代理）

`local_directory` 的 `execution_mode: "worktree"` 每轮任务新建一棵工作树
`<workspaces_root>/<scope>/<agent>-<hash>/worktree`。daemon 的续聊闸门
（`gateResumeToReachableSession`）对 dsh 要求本次 workdir 与 `prior_work_dir`
**是同一个目录**，所以这个模式下 `prior_session_id` 每轮都被清掉；DSH 自己的会话又按
cwd 分目录存（`~/.dsh/sessions/<cwd slug>/<session>/`，header.cwd 不可改）。两者叠加
就是「每轮新工作树 = 每轮新会话」，对话记忆清零。

`--stdio` 因此不直连原生 dsh，而是过一个 JSONL 代理
（[pkgs/dsh-multica-bridge/proxy.mjs](../pkgs/dsh-multica-bridge/proxy.mjs)），只改
`execute` 帧的两个字段：

1. `cwd` 换成每对话固定的符号链接
   `~/.dsh/multica/conversations/<key>/worktree`，每轮重新指向当前工作树；
2. `resume_session_id` 由代理按对话维护（`<key>/session.json`）：daemon 清掉的 id 在
   这里补回来，daemon 给的、属于旧工作树的 id 则丢弃（DSH 会以 cwd 不符拒绝）；
3. `key = sha256(仓库 common git dir, 分支名)`。worktree 模式下同一段对话（issue /
   chat）共用一条分支（multica MUL-6881），分支名就是对话标识；
4. 同一段对话的新一轮开始时，若 `owner.json` 里的 pid 还活着，先 SIGTERM 它——旧代理
   会把 cancel 帧写给自己那个 dsh、收尾后退出。也就是「续聊可以抢占正在跑的 turn」。

只改写 multica 自己造的托管工作树（`<envRoot>/worktree` 且 envRoot 里有 execenv 写的
`.managed_env.json`）；in_place 仓库、chat 的托管 workdir 一律原样透传。代理只依赖
协议 v1 的 `cwd` / `resume_session_id` 两个字段（0.8–0.13 未变），multica 升级不需要
跟着改。

验证：

```bash
# 同一段对话的连续两轮任务应当共用一个 session_id
sudo -u postgres psql -d multica -P pager=off -c \
  "select left(id::text,8) task, left(session_id,14) sess, left(work_dir,64) workdir
   from agent_task_queue where issue_id='<issue-id>' order by created_at desc limit 5;"
# 每对话一个符号链接，指向当前工作树；上一轮的树已删除时它是悬空的
ls -l ~/.dsh/multica/conversations/*/worktree
```

## MCP：归 profile 所有，multica 的工作区库保持空

### 实际生效的那条路

multica 任务跑的是 `multica` profile，它的 bundle 清单里带 `dsh-mcp`
（[pkgs/dsh-local](../pkgs/dsh-local/default.nix) 用
[modules/home/mcp-servers/servers.nix](../modules/home/mcp-servers/servers.nix)
的 dsh 视图渲染出 `cordis.patch.yml`）。这个 bundle 在**任务进程内**插入
`mcp-catalog` 等 MCP client：

- url 来自 `WORK_MCP_URL`，header 是 `Authorization: Bearer $WORK_MCP_TOKEN`；
- 两个值都在 `~/.config/dsh.env`（sops 渲染），由 `multica-daemon.service` 的
  `EnvironmentFile` 进进程环境，再被 `buildEnv` 原样传给每个任务的 dsh；
- 条目条件启用：env 缺任一个就自动 disabled，不会拖垮 profile 启动。

2026-11-29 实测：multica 任务里 `dsh-deepseek` 报「已注册 5 个上游子服务
（agent-docs / ci / db / k8s / loki）、共 30 个 `mcp__catalog__*` 工具」。

所以 task 要加一个 MCP，改的是 nix：`servers.nix` 的 `dsh` 视图 → `switch` →
下一轮任务生效（`package.json` 与 bundle 软链由 `dsh-sync-profiles` 每次启动同步，
任务的 dsh 进程天然拿到新清单）。

### multica 的工作区库为什么必须空

`execute` 帧里的 `mcp_servers` 是**另一条**独立的注入路径：runtime 会给每个条目
再建一个 MCP client。这条路的条目存在 multica 服务端、不带 token（设计如此），
`http://127.0.0.1:9110/catalog` 那种本地代理一旦退役，就变成一条谁都连不上的死链。

2026-11-29 实际踩到：库里遗留上面那条，升级 0.13.0 + dsh 0.2.2-rc.5 后每个 dsh
任务在 setup 阶段就挂：

```
DSH_RUNTIME_ERROR: mcp-client(catalog): initial connection or tool synchronization
failed: Version negotiation probe failed: fetch failed
```

现在 runtime 侧已降级（`packages/dsh-multica-runtime` 的 patch）：单条 MCP 起不来
只写一行 stderr 诊断并跳过，任务继续跑。但库仍应保持空 —— 这是**重复注入**，只会
制造同名 server 与死链：

```bash
multica workspace mcp list --output json   # 期望 []
multica workspace mcp remove <server-id>   # 清掉遗留条目（同时解绑所有 agent）
```

### 轮换 token 的坑

`dsh.env` 内容变了（sops 重渲染）不会改 unit 文本，home-manager 不会重启
`multica-daemon`；daemon 进程里还是旧 env，任务继续用旧 token。轮换后手动：

```bash
systemctl --user restart multica-daemon   # zen14 和 nova13 各一次
```
