# dsh-session-grep

DSH 工具插件：**无索引**的跨会话历史检索。每次调用用 ripgrep 现场解压会话仓库并做
字面子串匹配，结果按命中行数排序，每个会话给出标题、`seq`/事件类型、可读摘要与
`file:line`。

## 为什么不用上游 `experimental-session-search`

上游那套是 SQLite FTS5 派生索引。2026-12-03 在本机（1188 MB / 948 会话 / 约 160 万
事件）实测：

| | 上游 FTS5 | 本插件 |
|---|---|---|
| 首次可用成本 | 建库 **10 分钟**，内存峰值 **5.5 GB** | 0（无预热） |
| 磁盘 | 索引 **1.17 GB** | 0 |
| 单次查询 | 稳态毫秒级 | 工作区 **~1 s**，全库 **~5 s** |
| 语料变化 | 迁移重写 + 两轮全量重读 | 立即生效 |
| 单条坏会话 | **整轮失败**（`SESSION_QUERY_PERSISTENCE_FAILED`） | 只影响它自己 |
| 多进程并发写 | 与"稳定观测"冲突 | 无影响 |

索引的摊销逻辑要在"建一次、常驻、增量"下才成立；`:memory:` 索引让每次冷启动都重付
全额，而 30 秒工具超时又短于一次全量建库，于是它永远到不了终点。

## 工具

`session_grep(query, scope?, max_sessions?)`

| 参数 | 说明 |
|---|---|
| `query` | 必填。字面子串，大小写不敏感；不解释正则 |
| `scope` | `workspace`（默认，调用方 cwd）\| `all`（全部工作区）\| 绝对 cwd 路径 |
| `max_sessions` | 返回会话数，默认 8，上限 20 |

调用方自己的会话被排除。结果里的 `file:line` 可直接用于
`zstd -dc <file> | sed -n '<line>,+40p'` 读上下文。

## 实现

1. `rg -c --pre <zstdcat>`：一个 rg 进程扫完整个目录，只取「文件 → 命中行数」。
2. 只对计数最高的若干会话再解压一遍，取头部（cwd / 创建时间）、最后一条
   `session/title`、前几条命中行。

只用 `node:*` 内建模块，不 import `cordis` / `@deepseek-ai/*`；工具定义直接写编译后的
形状（`defineTool` 的产物），因此可以按绝对路径或包名挂载。

## 挂载

由 `modules/home/dsh/default.nix` 的 `sessionGrepBundle` 打成 bundle（`patch = null`，
只播种不插行），再由 `my-standard` preset 按包名挂载：

```yaml
- id: tool-session-grep
  name: 'dsh-session-grep'
```

## 测试

```sh
node test.mjs
```

不启动 DSH：用假 ctx 拿到注册的工具，按真实形状调用，覆盖注册形状、目录解析、
无历史目录的降级提示与空 query 拒绝。
