# dsh-tool-consult

咨询工具：把一个**更强模型的第二意见**做成工具契约。`ask`（全新子级）用于自带证据的单点问题，`discuss`（fork 子级，继承已完成轮次）用于设计讨论。

## 为什么不是直接用 `@deepseek-ai/dsh-tool-subagent`

那个包的 `description` 写死在 `providerWording()` 里，是委派语义：

```
Delegate a self-contained task to a subagent … to offload focused, independent work
— research, a scoped implementation, an analysis — so it does not consume this
conversation's context.
```

它的 Config 没有 `description` 字段，所以 `toolName: ask` 只换名字：模型读到的暗示仍是「我上下文不够用了才派出去」，而不是「这个判断值得更高的推理预算」。而 `@deepseek-ai/dsh-tools` README 的立场是明确的——**「新增工具使用指引不被鼓励：在工具自身的 schema 中描述它」**。

补一段 system prompt 也不解决：`ctx.systemPrompt.section()` 手写的段**不会随工具消失而消失**（「通过 `section()` 注册的段在其工具受限时仍会保留」）。工具一撤，那段话就成了指向不存在工具的幽灵指引。

所以这里把工具本身写出来。`guidance` 走 `ctx.tools.register()` 的同一 effect，语义是「仅当查看方作用域的注册项解析出该定义时才渲染」——工具不挂，文本一起消失；更近作用域的同名定义还会自动遮蔽旧段（「更近的同名定义会隐藏该段」）。

## 契约

| 方面 | 行为 |
|---|---|
| 启动 | `ctx.subagents.startActivation({ provider, label, prompt, parent, agentPreset?, agentOptions?, maxDepth?, signal, delivery: 'parent' })` |
| 返回 | `{ kind: 'activation', name }`，渲染成 `started <toolName> <name>`；客户端 subagent 目录 UI 认这个形状 |
| 答复 | 子级结算后由宿主把最终答复作为**完成通知**投给父级（`delivery: 'parent'`） |
| 续聊 | 不在本包：`send_message` 属于 `@deepseek-ai/dsh-tool-subagent-control`，按子级树内的名字寻址，名字就是上面的返回值 |
| 深度 | `ctx.subagents.resolveMaxDepth(config.maxDepth)`；`childDepth = parentDepth + 1`，越界即 `DEPTH_EXCEEDED` |

### `maxDepth` 的方向（踩过一次）

`maxDepth: 0` 会连**根 agent 自己**都禁止委派（根 depth 0，派子级得到 `1 > 0`）。要让「根能问、顾问不能再往下派」，正确值是 **`1`**，也正好是宿主默认值。preset 显式写它，免得宿主默认变了把咨询一起关掉。

### `guidance.order` 必须是白名单名字

`ctx.systemPrompt.getSectionOrder(name)` 只是查 `SECTION_ORDERS` 表，未知名字返回 `undefined`，而 `section()` 要求有限数字 → 抛 `order must be a finite number`。本插件用 `TOOL_SUBAGENT`（2800，委派/咨询这一档）。

## 配置

| 键 | 默认 | 含义 |
|---|---|---|
| `toolName` | `consult` | 模型看到的工具名；同一作用域内每个实例必须不同 |
| `provider` | 必填 | `spawn` 或 `fork`；非可继续后端在挂载期直接拒绝 |
| `agentPreset` | — | 子级 preset id；**只有进程内 spawn 接受**，fork 继承父级 |
| `agentOptions` | — | 子级路由：`{ provider, model, reasoningEffort, maxTokens }`（camelCase） |
| `maxDepth` | 宿主设置（1） | 绝对深度上限；咨询场景用 `1` |
| `advisor` | `the advisor` | description 里对对方的称呼，仅影响措辞 |

## 明确不做

- **不做模型自选路由**（原生 `modelSelection`）：宿主未挂 `/model-selection-settings` 时，模型自选的路由会被 `MODEL_ROUTE_NOT_ALLOWED` 拒掉；静态 `agentOptions` 是配置期定死的。换模型改 preset 那一行。
- **不改子级工具面**：顾问能不能写文件由 `agentPreset` 决定。
- **不缓存对话**：追问走 `send_message`；再 `ask` 一次是一次新计费，policy 里明说这是错误。

## 测试

`test.mjs` 用假 ctx 驱动 `apply()`，不起 dsh、不读写 `$DSH_HOME`，覆盖七条不变量（description/guidance 归属、spawn 与 fork 的措辞差异、深度提示方向、execute 的参数转发与提示词组装、非可继续后端拒绝、提供方后到与移除，以及直接用上游 `resolveChildDepth` 钉住 `maxDepth 0/1` 的方向）。

需要 `@deepseek-ai/*` 可解析，所以不在源码树里裸跑（同目录没有 `node_modules`）：

```sh
nix build .#checks.x86_64-linux.dsh-consult
# 或对着产物目录：
node "$(nix build --no-link --print-out-paths .#packages.x86_64-linux.dsh-tool-consult)"/lib/node_modules/dsh-tool-consult/test.mjs
```
