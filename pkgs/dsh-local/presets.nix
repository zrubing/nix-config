# 本地 agent preset 的声明行生成。
#
# ## 背景：0.1.7 起 preset 是声明行，不是目录
#
# 上游删除了 `$DSH_HOME/.agent-presets` 目录机制，preset 变成一条普通 cordis 行：
#
#     - insert:
#         - id: preset-<id>
#           name: '@deepseek-ai/dsh-agent-preset'
#           config: { id, name, description, order, plugins: [<普通 cordis 行>] }
#
# `plugins` 里就是普通插件行，`name` 可以是绝对包名或相对说明符。
#
# ## 为什么这里用绝对包名
#
# 旧方案把 preset 的资源放 `~/.dsh/profiles/<p>/nix-presets/`，行里写
# `./nix-presets/dsh-blackhole/lib/index.js`，于是需要：资源目录软链、目录级
# node_modules shim、以及「相对说明符统一加前缀」的重写规则 —— 三者都只是为了让
# 相对路径解析得到。
#
# 改成绝对包名后这些全部消失：本地工具被装成 npm 包（dsh-tool-processes /
# dsh-tool-ast-grep / @jojo/dsh-blackhole），preset 行直接写包名，由 dsh 的两锚点
# 解析（dsh 安装目录优先，profile 目录其次）找到 —— 与官方 preset 引用
# `@deepseek-ai/dsh-tool-bash` 完全同构。
#
# ## 两条 delta preset，两条整份 preset
#
#   my-minimal / my-ptc = shipped minimal / ptc 的行 + 本地增量
#     shipped 部分在**构建期**从 web-app bundle 的 presets/*.patch.yml 读取，所以
#     上游更新自动跟随；本地增量来自各自的 extras.cordis.yml。
#
#   router-standard / my-router-standard = 整份 agent.cordis.yml
#     它们不基于 shipped preset，是自成一体的路由套件。
#
# ## 失败要大声
#
# 上游改结构（shipped preset 不再恰好一条声明、ptc 的 compaction 行不再恰好一条
# 且只有 id/name 两个键）会让本 derivation 直接失败，不会静默产出漂移的 preset。
# 重写后若仍残留 `./` 说明符也失败 —— 那说明包名表漏了一项，该行会在运行期以
# "failed to import" 静默失效。
{
  lib,
  pkgs,
  # web-app bundle 的 presets/ 目录：shipped preset 声明的来源。
  webAppPresetsDir,
  # 每份源文件的重写表：{ <label> = { "<相对说明符>" = "<包名>"; }; }
  #
  # 为什么按文件分组而不是一张全局表：preset 的 `config.plugins[].name` 不受
  # app-boot 的 anchorInsertedPluginNames 处理（那个函数只走 insert 顶层与 group 的
  # config，不进 config.plugins），所以相对说明符保持原样、由运行期按 **profile 目录**
  # 解析。旧方案因此必须在每个 profile 里投一份 nix-presets 资源目录。
  #
  # 两份 router preset 用的是同名文件（router-bootstrap-v34.mjs / gitbash-executor.mjs），
  # 却要指向各自的包，所以映射必须按文件给。
  rewrites,
  # 确定性压缩后端的说明符。my-ptc 要用它替换 shipped `compaction-basic` 那一行 ——
  # 那条替换发生在下面的 yq -n 生成阶段，所以这个值必须作为字面量注入表达式，
  # 不能用 `strenv()` 读环境变量（未定义时 yq 静默给空串，产出的行 `name: ""` 直到
  # 运行期才以 `names no plugin` 暴露）。
  blackholeCompaction,
  # 按 provider/model 的压缩阈值覆盖（来自 modules/home/llm-routes/routes.nix）。
  # 必须注入每个 preset 的 compaction 后端行：profile 根层 compaction-basic 在
  # web-app 里是 disabled，agent preset 又把 shipped 行换成了 blackhole-compact，
  # 根层 patch 从来打不到实际运行的插件。
  compactionPolicies,
}:

let
  presetsDir = ../../modules/home/dsh/agent-presets;
  webAppPresets = webAppPresetsDir;

  # 把 patch 文件里的相对说明符重写成绝对包名。
  # 键是**字面写法**（如 `./tool-processes.js`，可能带 `?v=` 查询串），值是包名；
  # yq 的 sub() 用正则，所以键按正则转义后再锚定整串，避免 `./a.js` 误伤 `./a.js.map`。
  rewriteExpr = map: lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      from: to: ''| sub(${builtins.toJSON "^${lib.escapeRegex from}$"}; ${builtins.toJSON to})''
    ) map
  );

  # 把每个 map 的 `name` 键里的相对说明符重写成绝对包名。
  #
  # ## 为什么必须显式 `select(has("name"))`（实测，yq 4.53.3）
  #
  # yq 的 `|=` 是**路径赋值**，不是「先取值再写回」：路径 `.. | ... | .name` 里的
  # `.name` 是路径的最后一段，对没有该键的 map 求值时会**创建**它（值为 null）。
  # 后面挂的 `select(tag == "!!str")` 只过滤结果，拦不住键已经被建出来：
  #
  #     yq -n '{"a": {"b": 1}} | (.a.c | select(tag == "!!str")) |= "x"'
  #     → a: {b: 1, c: null}
  #
  # 所以 `..` 扫过的每一个没有 name 的 map 都会被补上一个 `name: null`。实测同一份
  # my-minimal/extras.cordis.yml：无守卫 5 处 `name: null`，加守卫 0 处，而重写结果
  # 两者相同 —— 守卫不改变功能，只堵住这个副作用。
  #
  # 落到 preset 上是灾难：`config`、`isolate` 这些子 map 全都被插进 `name: null`，
  # 而插件 Config 是严格 schema，"unknown key name" 让 preset 直接挂载失败。
  # 2026-09-28 实测：4 份自定义 preset 在 Web 设置页全部显示 "Failed to load"，
  # 报错含 `plan-mode: unknown key(s) name` / `tool-result-pruner: unknown key "name"`。
  #
  # 这是静默损坏 —— 构建期不报错，`--dump-config` 也只是多几行 `name: null`。所以
  # 除了守卫，下面还有一道后置断言（见 `checkNoStrayName`）。
  rewrite = label: name: src: ''
    cp ${src} "$TMPDIR/${name}"
    chmod u+w "$TMPDIR/${name}"
    yq -i '
      (.. | select(tag == "!!map") | select(has("name")) | .name | select(tag == "!!str")) |=
        (. ${rewriteExpr rewrites.${label}})
    ' "$TMPDIR/${name}"
  '';

  # 后置断言：文件里每个 `name` 键都必须是非空字符串。
  #
  # 两类静默损坏都落在这里，两者都是「build 通过、--dump-config 通过、运行期挂载
  # 失败」，只能靠断言在构建期抓：
  #   - yq `|=` 路径赋值补出的 `name: null`（见 rewrite 上方说明）→ 插件严格 schema
  #     报 "unknown key name"；
  #   - 生成阶段插入的空 name（曾因 `strenv()` 取到未定义变量而产出 `name: ""`）
  #     → loader 报 "names no plugin"。
  #
  # 对四个重写产物各跑一次，对最终 $out 再跑一次 —— 后者防的是本文件后续改动（比如
  # 再对载入的文档做 `|=`）重新把同一类漂移带回来。
  checkNoStrayName = file: ''
    stray=$(yq -r '
      [.. | select(tag == "!!map") | select(has("name"))
         | select((.name | type) != "!!str" or .name == "")] | length
    ' "${file}")
    [ "$stray" -eq 0 ] || {
      printf 'dsh-local presets: %s has %s non-string or empty "name" key(s)\n' "${file}" "$stray" >&2
      printf 'dsh-local presets: inspect with: yq '"'"'.. | select(tag == "!!map") | select(has("name")) | select((.name | type) != "!!str" or .name == "")'"'"' %s\n' "${file}" >&2
      exit 1
    }

    rows=$(yq -r '
      [.. | select(tag == "!!seq") | .[] | select(tag == "!!map") | select(has("id"))
         | select((has("name") | not) or (.name | type) != "!!str" or .name == "")] | length
    ' "${file}")
    [ "$rows" -eq 0 ] || {
      printf 'dsh-local presets: %s has %s plugin row(s) whose id carries no usable name\n' "${file}" "$rows" >&2
      exit 1
    }
  '';
in
pkgs.runCommand "dsh-local-presets-cordis.patch.yml"
  {
    nativeBuildInputs = [ pkgs.yq-go ];
    MIN_UP = "${webAppPresets}/minimal.patch.yml";
    PTC_UP = "${webAppPresets}/ptc.patch.yml";
    MIN_EX = presetsDir + "/my-minimal/extras.cordis.yml";
    MIN_META = presetsDir + "/my-minimal/preset.yml";
    PTC_EX = presetsDir + "/my-ptc/extras.cordis.yml";
    PTC_META = presetsDir + "/my-ptc/preset.yml";
    STD_UP = "${webAppPresets}/standard.patch.yml";
    STD_EX = presetsDir + "/my-standard/extras.cordis.yml";
    STD_META = presetsDir + "/my-standard/preset.yml";
    ROUTER_COMP = presetsDir + "/router-standard/agent.cordis.yml";
    ROUTER_META = presetsDir + "/router-standard/preset.yml";
    MYROUTER_COMP = presetsDir + "/my-router-standard/agent.cordis.yml";
    MYROUTER_META = presetsDir + "/my-router-standard/preset.yml";
  }
  ''
    set -euo pipefail

    # 三份 shipped preset 都必须是「恰好一条 agent-preset 声明」的形状。
    for patch in "$MIN_UP" "$PTC_UP" "$STD_UP"; do
      yq -e '.[0].insert[0].name == "@deepseek-ai/dsh-agent-preset"' "$patch" >/dev/null || {
        printf 'dsh-local presets: %s is not a shipped preset declaration patch\n' "$patch" >&2
        exit 1
      }
    done

    # ptc 的 compaction 组里必须恰好一条 compaction-basic —— 本地要把它换成
    # pi-blackhole 的确定性后端。多于一条说明上游改了结构，需人工决定怎么换。
    for patch in "$PTC_UP" "$STD_UP"; do
      compactionRows=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "compaction-basic")] | length' "$patch")
      [ "$compactionRows" -eq 1 ] || {
        printf 'dsh-local presets: shipped %s has %s compaction-basic rows, expected exactly 1\n' "$patch" "$compactionRows" >&2
        exit 1
      }

      # 这一行是整体替换（不是逐字段改写）。shipped 行一旦多出别的键，必须显式决定
      # 保留还是丢弃，否则会被替换静默吞掉。加键即构建失败。
      compactionKeys=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "compaction-basic") | keys] | flatten | unique | join(" ")' "$patch")
      [ "$compactionKeys" = "id name" ] || {
        printf 'dsh-local presets: shipped %s compaction-basic row has keys [%s], expected only id/name; update the replacement below accordingly\n' "$patch" "$compactionKeys" >&2
        exit 1
      }
    done

    # my-standard 把上游 standard 的 tool-jobs 行整行换成 pi-process（下游适配器）：
    # 三个 job_* 工具换成一个 `process`，per-process 告警开关与 logWatches 才拿得到。
    # 同样是整体替换 —— 上游这一行一旦多出 config 之类的键，必须显式决定取舍，
    # 否则会被下面的对象字面量静默吞掉。
    #
    # 不写 config：两个上限（maxOutputBytes / alertOutputBytes）的默认值在插件里
    # 单点定义（Config schema 与 apply 的兜底读同一对常量），preset 重复声明只会漂移；
    # deliverForeignJobs 也取默认 true —— 本 preset 没有 tool-jobs，投递职责只能在本插件。
    jobsRows=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "tool-jobs")] | length' "$STD_UP")
    [ "$jobsRows" -eq 1 ] || {
      printf 'dsh-local presets: shipped %s has %s tool-jobs rows, expected exactly 1\n' "$STD_UP" "$jobsRows" >&2
      exit 1
    }
    jobsKeys=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "tool-jobs") | keys] | flatten | unique | join(" ")' "$STD_UP")
    [ "$jobsKeys" = "id name" ] || {
      printf 'dsh-local presets: shipped %s tool-jobs row has keys [%s], expected only id/name; update the replacement below accordingly\n' "$STD_UP" "$jobsKeys" >&2
      exit 1
    }

    # my-standard 关掉 bash 的后台通道（enableRunInBackground: false）：
    # bash 的 `run_in_background` 参数描述写死了 "collect with job_output, stop
    # with job_kill"，而本 preset 已把 tool-jobs 换掉 —— 模型拿到 job id 也没有
    # 正确的收集指引（作业本身 `process list` 看得见，但文案是错的）。后台入口
    # 只留 `process start` 一处。这一行是「保留上游行 + 补 config」，所以先断言
    # 上游只有 id/name/disabled：多出 config 时必须显式决定合并还是丢弃。
    bashRows=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "tool-bash")] | length' "$STD_UP")
    [ "$bashRows" -eq 1 ] || {
      printf 'dsh-local presets: shipped %s has %s tool-bash rows, expected exactly 1\n' "$STD_UP" "$bashRows" >&2
      exit 1
    }
    bashKeys=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "tool-bash") | keys] | flatten | unique | join(" ")' "$STD_UP")
    [ "$bashKeys" = "id name disabled" ] || {
      printf 'dsh-local presets: shipped %s tool-bash row has keys [%s], expected only id/name/disabled; update the merge below accordingly\n' "$STD_UP" "$bashKeys" >&2
      exit 1
    }

    # my-standard 关掉 schedule 这一行（就地标 disabled，不删行、也不在 extras 里追加同 id 行
    # —— 同 id 的第二行会被 loader 判成 `duplicate loader entry id`）。
    #
    # 关掉的是模型侧能力，不是定时能力：`@deepseek-ai/dsh-schedule` 服务挂在 host 平面，
    # 已存在的任务照常触发并投递进目标 session，Web 的定时任务面板也照常在。消失的是四个
    # 工具（schedule_create / list / view / edit）以及 order 2500 的 `tool:schedule` 段 ——
    # 后者是工具定义里的 `guidance`，由 dsh-tools 按「该工具在本作用域可见」渲染，所以与工具
    # 同生同灭，不会留下指向不存在工具的孤儿文案。
    #
    # 留行而不是删行的理由：`--dump-config` 里还能看到「这里主动关掉了什么」，回滚是一个
    # 布尔值，且下面的产物断言能钉住它。
    scheduleRows=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "tool-schedule")] | length' "$STD_UP")
    [ "$scheduleRows" -eq 1 ] || {
      printf 'dsh-local presets: shipped %s has %s tool-schedule rows, expected exactly 1\n' "$STD_UP" "$scheduleRows" >&2
      exit 1
    }
    # 同样是「就地合并」而不是整体替换：上游给这行加键时必须显式决定保留还是丢弃，
    # 否则会被下面的 merge 静默吞掉。
    scheduleKeys=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "tool-schedule") | keys] | flatten | unique | join(" ")' "$STD_UP")
    [ "$scheduleKeys" = "id name" ] || {
      printf 'dsh-local presets: shipped %s tool-schedule row has keys [%s], expected only id/name; update the merge below accordingly\n' "$STD_UP" "$scheduleKeys" >&2
      exit 1
    }

    # my-standard 关掉整个委派组（`delegation`）：subagent / subagent_fork /
    # subagent_control 三个工具行，加上组内已随它一起关掉的 workflow 引擎与 workflow 工具。
    #
    # 为什么关父组而不是逐行关：这是一处能力决策（"这个 preset 是单 agent"），关成一行
    # 断言 + 一处改写，回滚也只动一处；在子行上各打一个 disabled 会留下多套开关和
    # 死配置（此前 workflow 的两处子行标记就是这种冗余，已随之删除）。
    #
    # 关的是模型面，不是服务：`ctx.subagents` 由 dsh-base 的 `@deepseek-ai/dsh-subagent`
    # 在 host 平面提供，agent-team / ACP / headless 等 `inject: subagents` 的消费者照常。
    # 组内 `isolate: workflowEngine` 随组一起失效，无其它消费者（tool-ralph 未挂载）。
    #
    # 关掉后少：subagent(1,859) / subagent_fork(1,527) / list_agents(889) /
    # wait_agent(476) / send_message(459) 五个 schema，加 order 2800 的
    # `tool:subagent` 段与 `subagent:identity` 运行上下文 —— 约 5.9 KB。
    delegationRows=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "delegation")] | length' "$STD_UP")
    [ "$delegationRows" -eq 1 ] || {
      printf 'dsh-local presets: shipped %s has %s delegation rows, expected exactly 1\n' "$STD_UP" "$delegationRows" >&2
      exit 1
    }
    # 组行是 group + isolate + config，键集比普通工具行宽；上游加键必须显式决定去留。
    delegationKeys=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "delegation") | keys] | flatten | unique | join(" ")' "$STD_UP")
    [ "$delegationKeys" = "id name group isolate config" ] || {
      printf 'dsh-local presets: shipped %s delegation row has keys [%s], expected id/name/group/isolate/config; update the merge below accordingly\n' "$STD_UP" "$delegationKeys" >&2
      exit 1
    }

    # my-standard 再关掉三个"非编码"工具行：tool-cordis（cordis_inspect 运行时自省）、
    # present（交付卡片）、tool-plugin-manager（插件管理）。
    #
    # 逐行断言 id → 键集：任何一行被上游加键都要显式决定去留，而不是被下面的 merge
    # 静默吞掉。`tool-plugin-manager` 自带 `!!js "!ctx.get('profileContext')"` 守卫
    # （无 profile 上下文时本就禁用）——这里把它钉成恒 disabled，保留原守卫表达式，
    # 回滚只需删掉这一处 merge。
    #
    # `tool-document` 是**故意保留**的：它只是 office 技能的工具门（`skill` 加载 office
    # 后才注册 document_* 工具，常驻 payload 里没有它们的 schema），而 `office` 技能本身
    # 挂在 host 平面（web-app 的 dsh-skill-office 行），preset 管不着。关掉这行会让技能
    # 目录继续列出 office、加载后指向永不存在的工具 —— 留着的成本远低于一个死技能。
    #
    # 一处跨行耦合（改这里必须一起看）：`present` 与 host 平面的
    # `ui:deliverable-file-references` 段配套；工具没了，那段"用 present 发布交付物"的
    # 指引就是错的，所以同一个 preset 通过 prompt-suppress 把它覆盖成空（见 extras.cordis.yml）。
    for pair in \
      "tool-cordis:id name" \
      "present:id name" \
      "tool-plugin-manager:id name disabled"
    do
      # 用 cut/sed 切 "id:键集"：bash 的百分号展开里要写花括号美元符，在 Nix 缩进
      # 字符串里属于插值语法，得转义才能通过求值 —— 换成管道既不动转义规则，也不用
      # 在注释里跟引号打架（踩过一次：不转义直接报 unexpected invalid token）。
      rowId=$(printf '%s' "$pair" | cut -d: -f1)
      wantKeys=$(printf '%s' "$pair" | sed 's/^[^:]*://')
      rowCount=$(ID="$rowId" yq -r '[.. | select(tag == "!!map") | select(.id? == strenv(ID))] | length' "$STD_UP")
      [ "$rowCount" -eq 1 ] || {
        printf 'dsh-local presets: shipped %s has %s %s rows, expected exactly 1\n' "$STD_UP" "$rowCount" "$rowId" >&2
        exit 1
      }
      rowKeys=$(ID="$rowId" yq -r '[.. | select(tag == "!!map") | select(.id? == strenv(ID)) | keys] | flatten | unique | join(" ")' "$STD_UP")
      [ "$rowKeys" = "$wantKeys" ] || {
        printf 'dsh-local presets: shipped %s %s row has keys [%s], expected [%s]; update the merge below accordingly\n' "$STD_UP" "$rowId" "$rowKeys" "$wantKeys" >&2
        exit 1
      }
    done

    # my-minimal：shipped minimal 自带的 compaction 组在构建期整组摘掉，由 extras 里那份
    # （blackhole 确定性后端 + toolResultPruner）替代。
    #
    # 为什么是摘掉而不是改写：同一份 `config.plugins` 里出现两个 id 为 `compaction` 的组，
    # loader 会以 `duplicate loader entry id` 拒绝整份 preset —— extras 头上的注释还按老
    # 结构写着"shipped 只有 persona / persistent-shell"，上游后来补了 compaction 组，于是
    # 两边各带一份。这里先断言 shipped 形状没变（恰好 1 组、键集固定），再整组删掉；
    # 压缩策略因此只有 extras 一处真源。
    minCompactRows=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "compaction")] | length' "$MIN_UP")
    [ "$minCompactRows" -eq 1 ] || {
      printf 'dsh-local presets: shipped %s has %s compaction groups, expected exactly 1\n' "$MIN_UP" "$minCompactRows" >&2
      exit 1
    }
    minCompactKeys=$(yq -r '[.. | select(tag == "!!map") | select(.id? == "compaction") | keys] | flatten | unique | join(" ")' "$MIN_UP")
    [ "$minCompactKeys" = "id name group isolate config" ] || {
      printf 'dsh-local presets: shipped %s compaction group has keys [%s], expected id/name/group/isolate/config; update the delete below accordingly\n' "$MIN_UP" "$minCompactKeys" >&2
      exit 1
    }

    ${rewrite "minimalExtras" "minimal-extras.yml" "$MIN_EX"}
    ${rewrite "ptcExtras" "ptc-extras.yml" "$PTC_EX"}
    ${rewrite "standardExtras" "standard-extras.yml" "$STD_EX"}
    ${rewrite "router" "router-agent.yml" "$ROUTER_COMP"}
    ${rewrite "myRouter" "my-router-agent.yml" "$MYROUTER_COMP"}

    # 重写不应给任何 map 补出 `name: null`。这是 yq `|=` 路径赋值的静默副作用：
    # 路径里对不存在的键取值会创建该键（见 rewrite 上方的说明）。少了这层校验，
    # 损坏会被原样搬进产物，直到运行期插件 schema 报 "unknown key name" 才炸 ——
    # 而 build 与 --dump-config 都是通过的。
    for f in minimal-extras.yml ptc-extras.yml standard-extras.yml router-agent.yml my-router-agent.yml; do
      ${checkNoStrayName "$TMPDIR/$f"}
    done

    # 重写后不应残留 ./ 说明符。
    for f in minimal-extras.yml ptc-extras.yml standard-extras.yml router-agent.yml my-router-agent.yml; do
      left=$(yq -r '[.. | select(tag == "!!map") | .name | select(tag == "!!str") | select(test("^\\./"))] | length' "$TMPDIR/$f")
      [ "$left" -eq 0 ] || {
        printf 'dsh-local presets: %s still has %s relative specifier(s) after rewrite; add them to rewrites\n' "$f" "$left" >&2
        exit 1
      }
    done

    yq -n -P '
      load(strenv(MIN_UP)) as $minUp | load("'"$TMPDIR"'/minimal-extras.yml") as $minEx | load(strenv(MIN_META)) as $minMeta |
      # my-minimal 的 shipped compaction 组整组摘掉（见上方断言处的说明），extras 那份
      # 才是本 preset 的压缩真源。
      ($minUp | del(.. | select(tag == "!!map") | select(.id? == "compaction"))) as $minSwapped |
      load(strenv(PTC_UP)) as $ptcUp | load("'"$TMPDIR"'/ptc-extras.yml") as $ptcEx | load(strenv(PTC_META)) as $ptcMeta |
      load(strenv(STD_UP)) as $stdUp | load("'"$TMPDIR"'/standard-extras.yml") as $stdEx | load(strenv(STD_META)) as $stdMeta |
      load("'"$TMPDIR"'/router-agent.yml") as $routerComp | load(strenv(ROUTER_META)) as $routerMeta |
      load("'"$TMPDIR"'/my-router-agent.yml") as $myRouterComp | load(strenv(MYROUTER_META)) as $myRouterMeta |

      # ptc 的 compaction-basic 整行换成 pi-blackhole 的确定性后端并钉住压力阈值。
      # 对象字面量整体替换（yq 的链式赋值在这里会静默丢掉新建的 config 键）。
      # thresholdRatio 0.4（上游 0.8 / 官方 router-standard 0.55）：与 my-minimal、
      # my-router-standard 统一，改这里要一起改那两处。
      ($ptcUp | (.. | select(tag == "!!map") | select(.id? == "compaction-basic")) |=
        {"id": "blackhole-compact", "name": ${builtins.toJSON blackholeCompaction}, "config": {"thresholdRatio": 0.4}}) as $ptcSwapped |
      ($stdUp | (.. | select(tag == "!!map") | select(.id? == "compaction-basic")) |=
        {"id": "blackhole-compact", "name": ${builtins.toJSON blackholeCompaction}, "config": {"thresholdRatio": 0.4}}
        | (.. | select(tag == "!!map") | select(.id? == "tool-jobs")) |=
        {"id": "pi-process", "name": "dsh-tool-pi-process"}
        # 不是整体替换：保留上游的 name/disabled（windows 上仍要禁掉 bash），只补 config。
        # 用 `*` 合并而不是 `.config.enableRunInBackground = ...`，后者在 yq 里会因为
        # 新建键被静默丢弃（同 compaction-basic 上方的注释）。
        | (.. | select(tag == "!!map") | select(.id? == "tool-bash")) |=
        (. as $row | {"config": {"enableRunInBackground": false}} * $row)
        # schedule：同款就地合并，保留上游 name，右侧的 disabled 覆盖（左侧无该键）。
        | (.. | select(tag == "!!map") | select(.id? == "tool-schedule")) |=
        (. * {"disabled": true})
        # 委派组整组关（见上方断言处的说明）：三个 subagent 工具行 + 组内的
        # workflow 引擎/工具一起失效。
        | (.. | select(tag == "!!map") | select(.id? == "delegation")) |=
        (. * {"disabled": true})
        # 四个非编码工具行（见上方断言处的说明）：运行时自省 / 交付卡片 /
        # 插件管理（office 工具行有意保留，见上方说明）。
        | (.. | select(tag == "!!map")
             | select(.id? == "tool-cordis" or .id? == "present"
                      or .id? == "tool-plugin-manager")) |=
        (. * {"disabled": true})) as $stdSwapped |

      [
        { "insert": [ { "id": "preset-my-minimal", "name": "@deepseek-ai/dsh-agent-preset",
            "config": { "id": "my-minimal", "name": $minMeta.name, "description": $minMeta.description,
                        "order": $minMeta.order, "plugins": ($minSwapped[0].insert[0].config.plugins + $minEx) } } ] },
        { "insert": [ { "id": "preset-my-ptc", "name": "@deepseek-ai/dsh-agent-preset",
            "config": { "id": "my-ptc", "name": $ptcMeta.name, "description": $ptcMeta.description,
                        "order": $ptcMeta.order, "plugins": ($ptcSwapped[0].insert[0].config.plugins + $ptcEx) } } ] },
        { "insert": [ { "id": "preset-my-standard", "name": "@deepseek-ai/dsh-agent-preset",
            "config": { "id": "my-standard", "name": $stdMeta.name, "description": $stdMeta.description,
                        "order": $stdMeta.order, "plugins": ($stdSwapped[0].insert[0].config.plugins + $stdEx) } } ] },
        { "insert": [ { "id": "preset-router-standard", "name": "@deepseek-ai/dsh-agent-preset",
            "config": { "id": "router-standard", "name": $routerMeta.name, "description": $routerMeta.description,
                        "order": $routerMeta.order, "plugins": $routerComp } } ] },
        { "insert": [ { "id": "preset-my-router-standard", "name": "@deepseek-ai/dsh-agent-preset",
            "config": { "id": "my-router-standard", "name": $myRouterMeta.name, "description": $myRouterMeta.description,
                        "order": $myRouterMeta.order, "plugins": $myRouterComp } } ] }
      ]
    ' > $out

    # 把 routes.nix 的模型级压缩策略注入每份 preset 实际使用的 compaction 行
    # （blackhole-compact，以及 router-standard 的 compaction-basic）。保留行内
    # 已有的 thresholdRatio 0.4 作为无显式策略模型的默认值；modelPolicies 只覆盖
    # 声明的 provider/model（当前是 openai/gpt-6.3-astra 的 250k 阈值 / 40k retain）。
    yq -i '
      (.. | select(tag == "!!map")
           | select(.id? == "blackhole-compact" or .id? == "compaction-basic"))
      |= (.config = ((.config // {}) * {"modelPolicies": ${builtins.toJSON compactionPolicies}}))
    ' "$out"

    # 五份本地 preset 各恰好一条实际装配的压缩行；每条都必须带上 astra 的模型策略，
    # 否则求值/构建通过但运行期仍退回到 0.4 的默认阈值（本轮 bug 的形态）。
    compactRows=$(yq -r '[.. | select(tag == "!!map")
      | select(.id? == "blackhole-compact" or .id? == "compaction-basic")] | length' "$out")
    [ "$compactRows" -eq 5 ] || {
      printf 'dsh-local presets: %s compaction backend row(s), expected 5 (one per local preset)\n' "$compactRows" >&2
      exit 1
    }
    missingPolicyRows=$(yq -r '[.. | select(tag == "!!map")
      | select(.id? == "blackhole-compact" or .id? == "compaction-basic")
      | select(([.config.modelPolicies[]?
                 | select(.provider == "openai" and .model == "gpt-6.3-astra")] | length) == 0)] | length' "$out")
    [ "$missingPolicyRows" -eq 0 ] || {
      printf 'dsh-local presets: %s compaction backend row(s) lack openai/gpt-6.3-astra modelPolicies\n' "$missingPolicyRows" >&2
      exit 1
    }

    # 最终产物再校验一次。上面校验的是四个重写产物，而 $out 还经过 load + `|=` 替换 +
    # 数组拼接 —— 每一步都可能重新引入 `name: null`（yq 的 `|=` 路径赋值是主要来源）。
    # 这里炸掉比运行期「4 份 preset 全部 Failed to load」好定位得多。
    ${checkNoStrayName "$out"}

    # my-standard 的 bash 后台通道必须真的是关的：合并被上游键变化影响时，丢 config
    # 不会报错，只会静默退回「bash 又能 run_in_background」。其他 preset 不受影响，
    # 所以只断言这一份。
    stdBashBg=$(yq -r '.[] | .insert[] | select(.id == "preset-my-standard") | .config.plugins[] | select(.id == "tool-bash") | .config.enableRunInBackground' "$out")
    [ "$stdBashBg" = "false" ] || {
      printf 'dsh-local presets: my-standard tool-bash enableRunInBackground is [%s], expected false\n' "$stdBashBg" >&2
      exit 1
    }

    # 同上：合并被上游键变化影响时，丢 disabled 不会报错，只会静默把 schedule 工具放回
    # 每个 agent 的提示词里 —— 只有这份 preset 该被断言。
    stdScheduleDisabled=$(yq -r '.[] | .insert[] | select(.id == "preset-my-standard") | .config.plugins[] | select(.id == "tool-schedule") | .disabled' "$out")
    [ "$stdScheduleDisabled" = "true" ] || {
      printf 'dsh-local presets: my-standard tool-schedule disabled is [%s], expected true\n' "$stdScheduleDisabled" >&2
      exit 1
    }

    # 委派组必须真的是关的：合并被上游结构变化影响时不会报错，只会静默把四个
    # 委派工具放回每个 agent 的工具表。
    stdDelegationDisabled=$(yq -r '.[] | .insert[] | select(.id == "preset-my-standard") | .config.plugins[] | select(.id == "delegation") | .disabled' "$out")
    [ "$stdDelegationDisabled" = "true" ] || {
      printf 'dsh-local presets: my-standard delegation disabled is [%s], expected true\n' "$stdDelegationDisabled" >&2
      exit 1
    }

    # my-minimal：compaction 只能有一份（extras 那份），shipped 的 compaction-basic 不得
    # 残留 —— 这两条是"删干净了没有"的直接证据，少了它们，重复 id 只会在挂载时才炸。
    minCompactCount=$(yq -r '[.[] | .insert[] | select(.id == "preset-my-minimal") | .config.plugins[] | select(.id? == "compaction")] | length' "$out")
    [ "$minCompactCount" -eq 1 ] || {
      printf 'dsh-local presets: my-minimal has %s compaction groups, expected exactly 1 (extras)\n' "$minCompactCount" >&2
      exit 1
    }
    minBasicLeft=$(yq -r '[.[] | .insert[] | select(.id == "preset-my-minimal") | .. | select(tag == "!!map") | select(.id? == "compaction-basic")] | length' "$out")
    [ "$minBasicLeft" -eq 0 ] || {
      printf 'dsh-local presets: my-minimal still carries %s shipped compaction-basic row(s)\n' "$minBasicLeft" >&2
      exit 1
    }

    # 三个非编码工具行同样必须真的是关的。
    for rowId in tool-cordis present tool-plugin-manager; do
      stdRowDisabled=$(ID="$rowId" yq -r '
        [.[] | .insert[] | select(.id == "preset-my-standard") | .config.plugins[]
         | select(.id? == strenv(ID)) | .disabled] | unique | join(",")' "$out")
      [ "$stdRowDisabled" = "true" ] || {
        printf 'dsh-local presets: my-standard %s disabled is [%s], expected true\n' "$rowId" "$stdRowDisabled" >&2
        exit 1
      }
    done

    # 组内的 workflow 两行此前是逐行标 disabled 的；整组关掉后那两处标记是死配置，
    # 必须已经从 my-standard 里消失，否则就是"两套开关"重新长回来。
    #
    # 只看 my-standard：shipped `ptc.patch.yml` 自己就把这两行标成 disabled（ptc 是
    # 程序调用面，不提供委派），my-ptc 因此合法地带着这两个标记。
    staleWorkflowMarks=$(yq -r '[.[] | .insert[] | select(.id == "preset-my-standard")
      | .. | select(tag == "!!map")
      | select(.id? == "tool-workflow" or .id? == "workflow-ptc")
      | select(.disabled == true)] | length' "$out")
    [ "$staleWorkflowMarks" -eq 0 ] || {
      printf 'dsh-local presets: %s child row(s) in the delegation group still carry a disabled mark; disable the group only\n' "$staleWorkflowMarks" >&2
      exit 1
    }
  ''
