# dsh-tool-consult

对话式同步 thread 咨询工具：把「和更强模型的同事来回讨论」做成工具契约。首轮阻塞等待顾问回复并返回 `{ thread, reply }`，后续带同一 `thread` 继续同一子会话；顾问侧按「多轮对话中的一轮」回应，父侧必须核验、回应、质疑并至少追问一轮，而不是问一次拿报告就走。

默认 preset 只挂一个工具 `ask`（`spawn` + `my-minimal`）。早期版本的 `discuss`（`fork`）与 `ask` 并存会让模型在「开始/继续」上选错：两者只是首轮上下文的两种来源，不是生命周期上的两个阶段；续聊统一靠 `thread`。插件仍支持把 `provider` 配成 `fork`（给未来的独立 fork 入口用），但默认 preset 不再挂第二个咨询工具。

## 为什么不是直接用 `@deepseek-ai/dsh-tool-subagent`

那个包的 `description` 写死在 `providerWording()` 里，是委派语义：

```
Delegate a self-contained task to a subagent … to offload focused, independent work
— research, a scoped implementation, an analysis — so it does not consume this
conversation's context.
```

它的 Config 没有 `description` 字段，所以 `toolName: ask` 只换名字：模型读到的暗示仍是「我上下文不够用了才派出去」，而不是「这个判断值得更高的推理预算、值得来回讨论」。而 `@deepseek-ai/dsh-tools` README 的立场是明确的——**「新增工具使用指引不被鼓励：在工具自身的 schema 中描述它」**。

补一段 system prompt 也不解决：`ctx.systemPrompt.section()` 手写的段**不会随工具消失而消失**（「通过 `section()` 注册的段在其工具受限时仍会保留」）。工具一撤，那段话就成了指向不存在工具的幽灵指引。

所以这里把工具本身写出来。`guidance` 走 `ctx.tools.register()` 的同一 effect，语义是「仅当查看方作用域的注册项解析出该定义时才渲染」——工具不挂，文本一起消失；更近作用域的同名定义还会自动遮蔽旧段（「更近的同名定义会隐藏该段」）。

## 对话契约

### 工具面

| 方面 | 行为 |
|---|---|
| 单入口 | 默认只挂 `ask`：不传 `thread` 开新 thread，传 `thread` 续同一 thread；不再同时挂 `discuss` |
| 首轮启动 | `ctx.subagents.startActivation({ provider, label, prompt, parent, agentPreset?, agentOptions?, maxDepth?, signal, delivery: 'caller' })`；按返回的 `messageId` 订阅子会话 `session/event` 捕获该轮答复，`activation.result` 只用于结算/失败映射 |
| 首轮 prompt | `CONVERSATION_FRAMING` + `Consultation mode: <mode>` + `MODE_FRAMING[mode]` + `question`（可选 `evidence`） |
| 首轮返回 | `{ thread: activation.name, reply }`；不产生延迟 completion notice；`presentationMeta` 为 `{ kind: 'activation', name }`；文本后缀提示用同一 thread 继续对话 |
| 续聊 | 参数 `thread` 经 `ctx.subagents.resolveName` 解析成子 Session id，`ctx.subagents.sendMessage` 唤醒/冷恢复同一子会话；按 `sendMessage` 返回的 `messageId` 从 `session/event` 精确取该轮 `assistant/message` 作为 `reply`，`subagent/end` 只确认结算 |
| 重复通知清理 | `sendMessage` 按 parent delivery 还会向父 inbox 注入本子级 `subagent-settled` 完成通知；工具在 `subagent/end` 时从 `agent.inbox` 移除该精确子级的 pending notice，避免同一答复进入父上下文两次 |
| 续轮 prompt | `FOLLOW_UP_FRAMING` + 本轮 `question`（可选新 `evidence`）；仅显式传 `mode` 时才补 mode framing |
| 子会话历史 | 子级自己的 `spawn` 会话持久化；核心依赖 `sendMessage` 的 cold resume（需要 persistence + sessionQuery），保留子级自己的历史、preset 与模型选择 |
| 取消 | 首轮 abort 调 `activation.dispose()`；续聊 abort 调 `ctx.subagents.interrupt(childId, { kind: 'ancestor', agent: parent })` 并立即拒绝工具调用 |
| 深度 | `ctx.subagents.resolveMaxDepth(config.maxDepth)`；`childDepth = parentDepth + 1`，越界即 `DEPTH_EXCEEDED` |
| 并发 | `isConcurrencySafe: () => false`：同步调用阻塞父 turn，且同一 thread 的续聊不能并发交错 |

### 顾问侧 framing

每轮都告诉顾问这是一次**进行中的多轮讨论**，不是一次性报告生成器：

- 先回应父本轮消息与 thread 历史中的具体点；
- 本轮保持聚焦：当前立场与理由 + 接下来需要的 1–3 个事实/问题/决定；
- 标明假设与什么会推翻自己；
- 父明确要求收敛/终稿或已经收敛前，不写完整最终建议。

`MODE_FRAMING` 各 stance：`review`（先报最严重缺陷/未验证项及触发证据）、`design`（当前倾向 + 决定性取舍 + 需父确认的事实）、`decision`（当前唯一答案 + 已排除选项与约束 + 什么仍会改变它）、`unblock`（最可能的缺口 + 下一个验证探针及其结果）。

### 父侧 guidance

工具 guidance 要求：

- 咨询是**与更强模型同事的对话**，不是一次性神谕，也不是习惯；
- 开局给紧凑 brief（目标、约束、证据/文件指针），不倾倒巨型材料；
- 每一轮回复后都要**行动**：核验关键结论、回答顾问的问题、用证据反驳薄弱点；
- 当用户要求讨论/互相评审或决策影响大时，**至少在同一 thread 追问一轮**（发送核验结果、分歧或证伪问题），等顾问回应后再给用户最终答复；
- 续轮只发 delta；同一问题不开第二个 thread；
- 收敛或分歧明确时结束；最终答复要说明顾问立场、父核验/质疑了什么、结果改变了什么；
- 回复是证据不是裁决。

### 恢复边界

- 这是 **subagent tree 内的 cold resume**，不是顶层 `session/list` / `session/resume`：恢复入口只有父会话的 `resolveName` + `sendMessage`，要求父会话活着（或已被恢复）。
- 父 DSH 进程重启后，只要父会话恢复、persistence 与 sessionQuery 在，旧 `thread` 仍能按父会话 catalog 找到子会话并冷恢复；落地时用真实重启场景验证。
- 不支持两个 DSH 进程同时继续同一个子会话（上游明确把 cross-process continuation 列为未做）；子级日志被删/损坏会报 `NOT_RESUMABLE`。

### `maxDepth` 的方向（踩过一次）

`maxDepth: 0` 会连**根 agent 自己**都禁止委派（根 depth 0，派子级得到 `1 > 0`）。要让「根能问、顾问不能再往下派」，正确值是 **`1`**，也正好是宿主默认值。preset 显式写它，免得宿主默认变了把咨询一起关掉。

### `guidance.order` 必须是白名单名字

`ctx.systemPrompt.getSectionOrder(name)` 只是查 `SECTION_ORDERS` 表，未知名字返回 `undefined`，而 `section()` 要求有限数字 → 抛 `order must be a finite number`。本插件用 `TOOL_SUBAGENT`（2800，委派/咨询这一档）。

## 参数

| 参数 | 必填 | 含义 |
|---|---|---|
| `question` | 是 | 本轮消息；首轮给目标/约束/需要顾问看的事实，追问直接回答它的问题、质疑具体点或补新证据 |
| `mode` | 新 thread 必填 | `review` / `design` / `decision` / `unblock`；首轮承载 mode framing，续聊可省略（除非 stance 改变） |
| `evidence` | 否 | 本轮决定性事实（路径+行号、命令输出、报错、测量）；续聊只放新增证据 |
| `thread` | 否 | 之前返回的 thread id；传入即续聊同一子会话，不传即新开 thread |

## 配置

| 键 | 默认 | 含义 |
|---|---|---|
| `toolName` | `consult` | 模型看到的工具名；同一作用域内每个实例必须不同 |
| `provider` | 必填 | `spawn` 或 `fork`；非可继续后端在挂载期直接拒绝（thread 续聊依赖冷恢复） |
| `agentPreset` | — | 子级 preset id；**只有进程内 spawn 接受**，fork 继承父级 |
| `agentOptions` | — | 子级路由：`{ provider, model, reasoningEffort, maxTokens }`（camelCase） |
| `maxDepth` | 宿主设置（1） | 绝对深度上限；咨询场景用 `1` |
| `advisor` | `the advisor` | description 里对对方的称呼，仅影响措辞 |

## 明确不做

- **不做模型自选路由**（原生 `modelSelection`）：宿主未挂 `/model-selection-settings` 时，模型自选的路由会被 `MODEL_ROUTE_NOT_ALLOWED` 拒掉；静态 `agentOptions` 是配置期定死的。换模型改 preset 那一行。
- **不改子级工具面**：顾问能不能写文件由 `agentPreset` 决定。
- **不缓存父对话**：spawn 子级不继承父历史，每轮由父级显式给证据；fork 只做创建时已完成轮次的一次性种子，后续父级轮次不会自动同步。
- **不提供顶层 session 管理**：没有 `session/list`/独立 `session/resume`/跨进程共享子会话。
- **不再挂双咨询工具**：默认 preset 只有一个 `ask`，避免把「新开 thread」和「同 thread 续聊」误当成两个工具。

## 测试

`test.mjs` 用假 ctx 驱动 `apply()`，不起 dsh、不读写 `$DSH_HOME`，覆盖十一条不变量（description/guidance 归属与多轮对话措辞、spawn 与 fork 的措辞差异、深度提示方向、首轮 caller delivery 与 conversation/mode framing、`{thread, reply}` 返回、续聊 resolveName+sendMessage+按 messageId 捕获 `session/event` 及 follow-up framing、参数校验、失败映射、取消路径、非可继续后端拒绝与提供方后到/移除、work-sync 额外回合不污染本轮答复，以及直接用上游 `resolveChildDepth` 钉住 `maxDepth 0/1` 的方向）。

需要 `@deepseek-ai/*` 可解析，所以不在源码树里裸跑（同目录没有 `node_modules`）：

```sh
nix build .#checks.x86_64-linux.dsh-consult
# 或对着产物目录：
node "$(nix build --no-link --print-out-paths .#packages.x86_64-linux.dsh-tool-consult)"/lib/node_modules/dsh-tool-consult/test.mjs
```
