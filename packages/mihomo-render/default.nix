{
  writeShellApplication,
  jq,
  yq-go,
  coreutils,
}:

# mihomo 配置渲染器：把「加密的 base 配置」与「nix 侧的偏好声明」合成一份
# 可直接启动的 YAML（密码仍是占位符，由调用方替换）。
#
# 抽成独立脚本的原因：同一套合并语义原先内嵌在 mihomo-prepare-config 的
# systemd unit 里，任何需要“生成一份等价配置”的场合（导出给别的客户端、
# 生成测试样本）都得复制一遍，而这段逻辑有几个必须保持一致的细节：
#
#   · 对象逐键深合并，extra 胜出；数组用 `*+` **追加**（proxies 天然是多份）；
#   · `rules` 整份来自 extra，不参与合并，且 base 里出现 `rules` 直接报错——
#     两边对“密文里的 rules”处理本来就不一致（sib 会生效，miho 会被顶到
#     MATCH 之后失效），同一种写法两种结果，所以不留这个入口；
#   · 规则里的 `__NETPOLICY_<键>__` token 必须展开成多条，真值在
#     net-policy-addresses.json；token 不是合法 CIDR/域名，忘展开时 mihomo
#     加载会直接报错，不会静默跑错。
writeShellApplication {
  name = "mihomo-render";

  runtimeInputs = [
    jq
    yq-go
    coreutils
  ];

  text = ''
    usage() {
      cat <<'EOF'
    mihomo-render - 合成 mihomo 配置（密码保留占位符）

    用法:
      mihomo-render --base <yaml> --extra <yaml> --nodes-raw <json> \
                    --nodes-jq <jq> --tokens <json> --addresses <json> \
                    [--drop-suffix <suffix>] [--drop-name <名[,名...]>] \
                    [--url-test-eager] [--dump-addresses <json>] --out <yaml>

    必需参数:
      --base       加密的 base 配置（mihomo 方言 YAML）
      --extra      nix 侧的偏好声明（含 rules 与 tun）
      --nodes-raw  节点清单明文 JSON（唯一事实源）
      --nodes-jq   节点清单到 mihomo 方言的转换器（lib/proxy-nodes.jq）
      --tokens     net-policy 的 token 声明 JSON
      --addresses  net-policy 的敏感地址表 JSON（token 展开来源）
      --drop-suffix 后缀：proxies 名字以它结尾就从 proxies 与 proxy-groups
                    成员里删掉（本机没有 v6 时传 -v6；默认不删）
      --drop-name   精确名字（逗号分隔）：把这些节点从 proxies 与 proxy-groups
                    成员里删掉（本机有 v6 时用它剔除同节点的 v4 腿）。
                    名字必须命中至少一个节点，否则报错 —— 节点改名后不许静默失效。
      --url-test-eager  给所有 type: url-test 的组写 lazy: false 与
                    max-failed-times: 2（select / fallback / load-balance 不动）。
                    默认的 lazy 体检只在组最近 interval 内被用过才跑，空闲组里的
                    死节点会一直保持 alive；指数退避又会让「连续 N 次失败」凑不齐。
      --dump-addresses 把合并后的地址表（节点 server/server6 已并入）写到这个
                    路径；net-policy 的 v6 白名单与 token 展开都读这一份，
                    不再各自重算（默认不写）
      --out        输出文件路径（- 表示 stdout）

    环境变量:
      无
    EOF
    }

    base="" extra="" nodes_raw="" nodes_jq="" tokens="" addresses="" out="" drop_suffix="" drop_name="" url_test_eager="" dump_addresses=""

    while [ $# -gt 0 ]; do
      case "$1" in
        --base)      base="$2"; shift 2 ;;
        --extra)     extra="$2"; shift 2 ;;
        --nodes-raw) nodes_raw="$2"; shift 2 ;;
        --nodes-jq)  nodes_jq="$2"; shift 2 ;;
        --tokens)    tokens="$2"; shift 2 ;;
        --addresses) addresses="$2"; shift 2 ;;
        --drop-suffix) drop_suffix="$2"; shift 2 ;;
        --drop-name) drop_name="$2"; shift 2 ;;
        --url-test-eager) url_test_eager=1; shift ;;
        --dump-addresses) dump_addresses="$2"; shift 2 ;;
        --out)       out="$2"; shift 2 ;;
        -h|--help)   usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
      esac
    done

    for v in base extra nodes_raw nodes_jq tokens addresses out; do
      if [ -z "''${!v}" ]; then
        echo "缺少必需参数: --''${v//_/-}" >&2
        exit 2
      fi
    done

    workdir="$(mktemp -d)"
    trap 'rm -rf "$workdir"' EXIT

    # 拒绝 base 里自带 rules：分流规则只由 net-policy 声明。
    if [ "$(yq eval 'has("rules")' "$base")" = "true" ]; then
      echo "base 配置里有 rules：分流规则只由 net-policy 声明，请从密文删掉" >&2
      exit 1
    fi

    # 节点清单：按 mihomo 方言转换后并入 proxies。
    # 转换器同时把节点地址并入密文地址表（.addresses）：直连表由节点集合派生，
    # 退役/新增节点不用再手改 net-policy-addresses.json。
    jq -f "$nodes_jq" --slurpfile addr "$addresses" "$nodes_raw" > "$workdir/nodes.json"
    jq '.addresses' "$workdir/nodes.json" > "$workdir/addresses.json"
    addresses="$workdir/addresses.json"

    # 合并后的直连表落盘。节点地址（含只存在于节点清单里的 v6 字面量）只有这一份，
    # net-policy 的 v6 白名单必须读它：读原始密文表等于漏掉整类地址。
    # 落盘复用同一次推导，不给第二份实现留漂移空间。
    if [ -n "$dump_addresses" ]; then
      install -m 0600 "$workdir/addresses.json" "$dump_addresses"
    fi

    # 规则 token 展开。用 jq 而不是 yq：yq-go 不支持 if/then 表达式，而这里
    # 需要「一条字符串变多条」（IP-CIDR / DOMAIN-SUFFIX 一条一个值）。
    yq -o=json -I=0 '.rules' "$extra" > "$workdir/rules.tmpl.json"
    jq --slurpfile a "$addresses" '
      def np_lines($addr):
        . as $t
        | ($t | ltrimstr("__NETPOLICY_") | rtrimstr("__")) as $k
        | ($addr[$k] // error("net-policy-addresses 里没有键 \($k)"))[];
      def expand_rule($addr):
        if test("__NETPOLICY_") then
          capture("^(?<t>[^,]+),(?<v>[^,]+),(?<rest>.*)$") as $m
          | [ $m.v | np_lines($addr) ] as $vals
          | $vals[] as $v | "\($m.t),\($v),\($m.rest)"
        else . end;
      map(expand_rule($a[0]))
    ' "$workdir/rules.tmpl.json" > "$workdir/rules.json"

    # 代理入口 token 展开成几个纯数组；条件性注入（fakeip v6 段、旁路端口）
    # 在 jq 侧算成可直接深合并的对象 —— yq 里写 if 会 lexer 报错。
    jq --slurpfile a "$addresses" '
      def np_lines($addr):
        . as $t
        | ($t | ltrimstr("__NETPOLICY_") | rtrimstr("__")) as $k
        | ($addr[$k] // error("net-policy-addresses 里没有键 \($k)"))[];
      def np_expand($addr):
        map(if test("^__NETPOLICY_") then np_lines($addr) else . end);
      { fake_ip_filter: (.dnsDirect | np_expand($a[0])),
        route_exclude: (.tunnelExclude | np_expand($a[0])),
        real_address_geosites: [ (.realAddressGeosites // [])[] | "geosite:\(.)" ],
        dns_extra: (if .fakeip6 != null then { "fake-ip-range6": .fakeip6 } else {} end),
        listener_extra:
          (if .forcedProxy != null
           then [ { name: .forcedProxy.name, type: "socks",
                    port: .forcedProxy.port, listen: "127.0.0.1",
                    proxy: .forcedProxy.proxy } ]
           else [] end) }
    ' "$tokens" > "$workdir/net-policy.json"

    yq eval --null-input "
      load(\"$base\") as \$base |
      load(\"$extra\") as \$extra |
      load(\"$workdir/nodes.json\") as \$nodes |
      load(\"$workdir/rules.json\") as \$rules |
      load(\"$workdir/net-policy.json\") as \$np |
      ((\$base *+ (\$extra | del(.rules)))
        | .proxies = ((.proxies // []) + (\$nodes.miho // []))
        | .rules = \$rules
        | .dns[\"fake-ip-filter\"] = (((.dns[\"fake-ip-filter\"] // []) + \$np.fake_ip_filter) | unique)
        | .tun[\"route-exclude-address\"] = (((.tun[\"route-exclude-address\"] // []) + \$np.route_exclude) | unique)
        | .dns = ((.dns // {}) * \$np.dns_extra)
        | .listeners = ((.listeners // []) + \$np.listener_extra))
    " > "$workdir/out.yaml"

    # fake-ip-filter 只说「要真实地址」，nameserver-policy 才说「谁给」；上游取 base 的 direct-nameserver。
    yq -o=json "$workdir/out.yaml" > "$workdir/out.dns.json"
    jq --slurpfile np "$workdir/net-policy.json" '
      def is_ip_literal:
        (type == "string")
        and (test("^[0-9]+(\\.[0-9]+){3}(/[0-9]{1,3})?$")
             or test("^[0-9a-fA-F:]*:[0-9a-fA-F:.]*(/[0-9]{1,3})?$"));
      ((.dns // {})["direct-nameserver"] // null) as $dn_raw
      | (if ($dn_raw | type) == "array" then $dn_raw[0] else $dn_raw end) as $ns
      | ($np[0].real_address_geosites // []) as $geo
      | ($np[0].fake_ip_filter // []) as $direct
      | if ($geo | length) > 0 and $ns == null then
          error("base 缺 dns.direct-nameserver：必须真实解析的域名没有可用的直连上游")
        else . end
      | .dns = (
          (.dns // {})
          | .["fake-ip-filter"] = (((.["fake-ip-filter"] // []) + $geo) | unique)
          # 排除项里的 IP/CIDR 不是域名，不能当这张表的键。
          | .["nameserver-policy"] = (
              (.["nameserver-policy"] // {})
              + ((($geo + ($direct | map(select(is_ip_literal | not)))) | unique)
                 | map({ (.): $ns }) | add // {})
            )
        )
    ' "$workdir/out.dns.json" > "$workdir/out.dns.patched.json"
    yq -P "$workdir/out.dns.patched.json" > "$workdir/out.yaml"

    # 剔除节点：--drop-suffix 按后缀（本机没有可用 v6 时用），--drop-name 按
    # 精确名（本机有 v6 时剔除同节点的 v4 腿）。两者都从 proxies 与组成员里删，
    # 属于「本机这一刻不该出现的出站」，而不是只改某一个组 —— 否则 include-all
    # 的其它组（全部节点/自动选择）仍会把那条腿当候选，等于没修。
    #
    # 用 jq 而不是 yq：这份 yq 构建不支持 if/then（仓库里另有注释记过同一坑），
    # 而 include-all 组没有 proxies 字段，必须能「有就过滤、没有就原样保留」。
    # 先转 JSON 再转回 YAML，语义不变；注释与锚点在这份生成物里本来就没有。
    #
    # --drop-name 命中不到任何节点时直接报错：节点改名/退役后，这条剔除会静默
    # 变成 no-op，而症状正是它当初要修的那类「默认出口悄悄退回到坏腿」。
    if [ -n "$drop_suffix" ] || [ -n "$drop_name" ]; then
      yq -o=json "$workdir/out.yaml" > "$workdir/out.json"
      jq --arg sfx "$drop_suffix" --arg names "$drop_name" '
        def hit($n; $wanted; $sfx):
          (($sfx | length) > 0 and ($n | endswith($sfx)))
          or (($wanted | index($n)) != null);

        ($names | split(",") | map(select(length > 0))) as $wanted
        | ([.proxies[]?.name] + [."proxy-groups"[]? | .proxies[]?]) as $present
        | [$wanted[] | select(. as $w | ($present | index($w)) == null)] as $missing
        | if ($missing | length) > 0
          then "--drop-name 没命中任何节点：\($missing | join(", "))（节点改名或退役了？）" | halt_error(1)
          else . end
        | .proxies = ((.proxies // [])
            | map((.name // "") as $n | select(hit($n; $wanted; $sfx) | not)))
        | ."proxy-groups" = ((."proxy-groups" // []) | map(
            if has("proxies") then
              .proxies = (.proxies | map(. as $n | select(hit($n; $wanted; $sfx) | not)))
              | if (.proxies | length) == 0 then .proxies = ["DIRECT"] else . end
            else . end))
      ' "$workdir/out.json" > "$workdir/out.filtered.json"
      yq -P "$workdir/out.filtered.json" > "$workdir/out.yaml"
    fi

    # url-test 组关掉懒体检，并让失败计数更快触发强制体检。
    #
    # 两个默认值叠在一起会让死节点长期「活着」：
    #   · lazy: true —— 只有组在最近一个 interval 内被用过才体检；只服务单域名
    #     的组一旦空闲，检查就整轮跳过，alive 与 delay 停留在故障前的值。
    #   · max-failed-times: 5 + timeout: 5s —— 指数退避把失败摊到 17 秒以上时，
    #     计数在 5 秒处被清零，永远凑不满 5 次，强制体检也不会发生。
    # 2026-12-09 18:03–18:07 就是这样把一次 4 分钟的 v4 链路故障放大成 turn error
    # （详见 docs/net-invariants.md）。只动 url-test：select 不体检，fallback /
    # load-balance 的选点语义不同，改这两个字段没有依据。
    if [ -n "$url_test_eager" ]; then
      yq -o=json "$workdir/out.yaml" > "$workdir/out.json"
      jq '
        ."proxy-groups" = ((."proxy-groups" // []) | map(
          if .type == "url-test"
          then .lazy = false | ."max-failed-times" = 2
          else . end))
      ' "$workdir/out.json" > "$workdir/out.eager.json"
      yq -P "$workdir/out.eager.json" > "$workdir/out.yaml"
    fi

    # 组成员必须存在。显式 proxies 里写了不存在的名字时，mihomo 在启动阶段以
    # `Parse config error: proxy group[N]: <组名>: 'X' not found` 直接 fatal，
    # 而这条错误要等 systemd 反复重启才在日志里看见（2026-11-05：退役节点后
    # DNS 组仍手写旧名字，服务掉了 6 分钟）。这里前移到 prepare，一次说清
    # 「哪个组 → 哪个名字」，同时保留 mihomo 的原文错误作为交叉验证。
    #
    # 合法成员：proxies 里的名字、其它组名、mihomo 内建策略。
    # 用 jq 做判定而不是在 yq 里写表达式：yq-go 的 if/then 支持不稳（见上）。
    yq -o=json "$workdir/out.yaml" > "$workdir/out.check.json"
    jq -e '
      ["DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE", "GLOBAL"] as $builtin
      | ([.proxies[]?.name] + [."proxy-groups"[]?.name] + $builtin) as $known
      | [ ."proxy-groups"[]?
          | select(has("proxies"))
          | . as $g
          | $g.proxies[]
          | select(. as $m | $known | index($m) | not)
          | "\($g.name) → \(.)" ] as $bad
      | if ($bad | length) > 0
        then "proxy-groups 引用了不存在的成员（检查密文 base 的组定义）：\n" + ($bad | join("\n")) | halt_error(1)
        else true end
    ' "$workdir/out.check.json" > /dev/null

    if [ "$out" = "-" ]; then
      cat "$workdir/out.yaml"
    else
      # 生成物含凭据占位符与节点信息，默认只给属主读。
      install -m 0600 "$workdir/out.yaml" "$out"
    fi
  '';

  meta = {
    description = "合成 mihomo 配置（密码保留占位符）";
    mainProgram = "mihomo-render";
  };
}
