{
  writeShellApplication,
  mihomoRender,
  agenix,
  coreutils,
  gnused,
  jq,
  yq-go,
  lib,
  # 由调用方从 nixosConfigurations.<host>.config 注入 —— 包本身拿不到模块求值结果
  extraConfigFile,
  tokensFile,
  nodesJq,
  nodesMergeJq,
  agenixRules,
  # 密文所在目录（flake input 的 store 路径）+ 仓库内相对路径
  secretsRoot,
  mihoConfRel,
  # 条目清单拆两份：meta 明文（不加密，直接读），creds 密文（agenix 解）
  nodesMetaRel,
  nodesCredsRel,
  relayPasswordRel,
  addressesRel,
  # 手机端私有覆盖（加密）。含内网主机名等不该进公开仓库的定向规则。
  mobileExtraRel ? "",
}:

# 导出一份 Clash 方言的完整配置（含明文凭据），用于交给别的客户端。
#
# 与 mihomo 运行时用的是同一条渲染管线（mihomo-render）：解析语义只有一份实现，
# 导出物与机器上跑的东西不会漂移。区别只在最终落点 —— 这里写到指定文件，
# 且不碰 /run、不重启任何服务。
#
# 凭据处理：四份密文在本地用 agenix 现解，只在临时目录里存在；输出物含明文
# 密码，因此权限固定 0600。加密投递交给 handoff，不要直接放到可公开访问的位置。
writeShellApplication {
  name = "clash-export";

  runtimeInputs = [
    mihomoRender
    agenix
    coreutils
    gnused
    jq
    yq-go
  ];

  text = ''
    usage() {
      cat <<'EOF'
    clash-export - 导出一份完整的 Clash 配置

    用法:
      clash-export [-o <输出文件>] [--stdout]

    选项:
      -o, --out <路径>   写到指定文件（默认 ./exported.yaml，权限 0600）
      --stdout           写到标准输出（含明文凭据，慎用于管道/重定向）
      --raw              不做移动端适配，原样输出机器上跑的那份
      --mobile-extra <路径>
                         移动端额外合并这份 YAML：rules 前置，其余键覆盖。
                         可重复给多次，按出现顺序依次合并。用于声明手机专属
                         项，避免手改产物后下次导出又漂回去。与 --raw 互斥。
                         仓库里的手机端覆盖只有加密那一份（miho-conf/
                         mobile-extra.yaml.age，自动合并）；仓库内不放明文
                         覆盖文件。
                         额外代理写在 append-proxies（列表）里，会追加到
                         base 的 proxies 之后；直接写 proxies 仍是整段覆盖。
                         TUN 路由例外：remove-tun-route-exclude /
                         append-tun-route-exclude 分别从 route-exclude-address
                         删除/追加 CIDR（列表），不会整体覆盖 tun。
                         exclude-proxy-groups（列表）里的名字会以 ^name$
                         追加到所有 include-all 组的 exclude-filter，避免只给
                         指定规则用的条目被地区/自动选择组收去做健康检查。
      -h, --help         显示本帮助

    说明:
      · 配置与地址密文在本地现解，只在临时目录存在；
      · 与机器上运行中的配置同源（同一条渲染管线），不是另写一份；
      · 默认剔掉只对 Linux 主机成立的部分（见下） —— 手机端启动会不兼容；
      · 移动端模式会剔掉只在本机成立的回环上游；
        其余条目来自内置清单，不受影响；--raw 不剔除；
      · 产物含明文密码，默认 0600。

    默认剔除的字段（--raw 保留）:
      dns.listen          手机非 root 绑不了 53，交给客户端自己管
      listeners           0.0.0.0 监听在手机上是多余暴露面
      tun.auto-redirect   Linux nftables 特性，Android 用 VpnService 不认
      tun.auto-redirect-output-mark   同上，skb mark 只对 Linux 本机有意义
      tun.dns-hijack      同上，由客户端接管

    移动端的 IPv6 策略（--raw 保留）:
      ipv6                保持 true：部分目标只提供 IPv6 地址，关闭后
                          无法建立连接。
      dns.ipv6            关掉：域名只解析 A，避免部分网络下优先走 IPv6
                          带来额外等待。
      dns.fake-ip-range6  没有 IPv6 出口时不分配 IPv6 映射地址。
      （移动端 TUN 侧没有 IPv6 地址；该开关只影响出站拨号，不会给 TUN 加 v6。）
    EOF
    }

    out="exported.yaml"
    to_stdout=0
    raw=0
    mobile_extras=()

    while [ $# -gt 0 ]; do
      case "$1" in
        -o|--out)  out="$2"; shift 2 ;;
        --stdout)  to_stdout=1; shift ;;
        --raw)     raw=1; shift ;;
        --mobile-extra) mobile_extras+=("$2"); shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
      esac
    done

    if [ "$raw" -eq 1 ] && [ ''${#mobile_extras[@]} -gt 0 ]; then
      echo "--mobile-extra 只在移动端适配下生效，与 --raw 互斥" >&2
      exit 2
    fi
    for f in ''${mobile_extras[@]+"''${mobile_extras[@]}"}; do
      [ -f "$f" ] || { echo "mobile-extra 不存在: $f" >&2; exit 2; }
    done

    workdir="$(mktemp -d)"
    trap 'rm -rf "$workdir"' EXIT

    # agenix 的 rules 用**仓库内相对路径**作属性名，所以必须先进到密文根目录
    # 用相对路径调用；直接传 /nix/store/... 绝对路径会匹配不上并报
    # "needs a rules file"。
    export AGENIX_RULES="''${AGENIX_RULES:-${agenixRules}}"
    secrets_root=${secretsRoot}

    decrypt() {
      local rel="$1" dest="$2"
      ( cd "$secrets_root" && agenix -d "$rel" ) > "$dest" 2>/dev/null || {
        echo "解密失败: $rel" >&2
        echo "提示：需要 age 私钥（~/.ssh/id_ed25519）与 AGENIX_RULES" >&2
        exit 1
      }
      [ -s "$dest" ] || { echo "解密结果为空: $rel" >&2; exit 1; }
    }

    # 五份输入：base 配置、条目 meta（明文）、条目 creds（密文）、上游凭据、地址表
    decrypt ${mihoConfRel}      "$workdir/base.yaml"
    decrypt ${nodesCredsRel}    "$workdir/nodes-creds.json"
    decrypt ${relayPasswordRel} "$workdir/hy2-password"
    decrypt ${addressesRel}     "$workdir/addresses.json"

    # meta（在不在）+ creds（连哪里）→ 转换器的输入，与主机上的 prepare 同一份逻辑。
    jq -f ${nodesMergeJq} --slurpfile c "$workdir/nodes-creds.json" \
      "$secrets_root/${nodesMetaRel}" > "$workdir/nodes.json"

    # 渲染（与 mihomo-prepare-config 同一条管线），密码仍是占位符。
    # 移动端固定按“没有 v6 出口”渲染：与本机 miho 在 v6 探测失败时的行为一致，
    # 先由渲染器把 `-v6` 后缀的备用条目整条摘掉（含 proxy-groups 里的名字）。
    render_args=(
      --base "$workdir/base.yaml"
      --extra ${extraConfigFile}
      --nodes-raw "$workdir/nodes.json"
      --nodes-jq ${nodesJq}
      --tokens ${tokensFile}
      --addresses "$workdir/addresses.json"
      --out "$workdir/merged.yaml"
    )
    # 不再按 -v6 后缀剥条目：手机有原生 v6 时，v6 字面量条目是唯一可用的
    # 境外出口，剥掉等于把港也退役。手机没有 v6 时它们健康检查不过，url-test /
    # fallback 自然会跳过 —— 代价只是一轮探测超时。
    mihomo-render "''${render_args[@]}"

    # 占位符替换。密码由 token_urlsafe 生成，只含 [A-Za-z0-9_-]，
    # sed 的替换串里不会出现需要转义的字符。
    hy2_pw="$(tr -d '\n' < "$workdir/hy2-password")"
    sed -e "s|__RELAY_HYSTERIA_PASSWORD__|$hy2_pw|g" \
      "$workdir/merged.yaml" > "$workdir/final.yaml"

    if grep -q "__RELAY_" "$workdir/final.yaml"; then
      echo "产物里仍有未替换的占位符，已中止" >&2
      exit 1
    fi

    # 移动端适配：剔掉只对 Linux 主机成立的字段。留在里面不会“稍微不对”——
    # 客户端要么起不来（绑不了 53）、要么多出不该有的监听面（0.0.0.0:10086）。
    #
    # IPv6 是另一类：不是“不成立”，而是移动端可能走一条与桌面不同的路径。
    # 因此下面只关闭 DNS 的 AAAA（域名继续解析 A），全局 ipv6 保留给
    # 只提供 IPv6 地址的目标。
    #
    # 用 `yq -P` 输出：不加 -P 时 yq 会把整份文档压成 flow style（rules 挤成
    # 一行超长数组），虽然仍是合法 YAML，但可读性差、部分解析器也不友好。
    # 同时改写到新文件，不用 -i：原地改写更容易丢掉原本的 block 排版。
    if [ "$raw" -eq 0 ]; then
      # 指向本机回环地址的条目在移动端没有对应监听，留着只会让测速白等超时。
      #
      # 整条管线走 YAML → JSON → jq → YAML：剔除要同时改 proxies 和
      # proxy-groups[].proxies（名字是字符串，得先收集被删的名字集合），
      # yq 的表达式写不了这种关联，jq 写起来是直白的。
      # TUN 参数按移动端的实际能力收窄：
      #   stack=system   移动端对 UDP 处理不稳，换成 gvisor。
      #   mtu=9000       桌面默认值对移动端过大，用户态栈要额外分片，
      #                  长 RTT 链路上会表现为 TLS 卡死。
      #   strict-route   只对 Linux 本机有意义，移动端由系统决定路由。
      yq -o=json '
        del(.dns.listen) |
        del(.listeners) |
        del(.tun.auto-redirect) |
        del(.tun.auto-redirect-output-mark) |
        del(.tun.dns-hijack) |
        del(.tun.strict-route) |
        .tun.stack = "gvisor" |
        .tun.mtu = 1500 |
        .ipv6 = true |
        .dns.ipv6 = false |
        del(.dns."fake-ip-range6")
      ' "$workdir/final.yaml" > "$workdir/mobile.json"

      # 指向 127.0.0.1 的条目在手机上不可用（本机没有对应监听），直接剔除。
      #
      # ipv6 保持 true：部分目标只提供 IPv6 地址，关闭后无法拨号。
      # dns.ipv6 保持 false：域名只解析 A，避免部分网络下优先走 IPv6
      # 带来额外等待。
      jq '
        def is_local: ((.server // "") | test("^(127\\.|::1$|localhost$)"));
        (.proxies // []) as $all
        | ($all | map(select(is_local)) | map(.name)) as $dropped
        | .proxies = ($all | map(select(is_local | not)))
        | (."proxy-groups" // []) as $groups
        # 组里没有可用成员时，url-test 会把请求固定在一个不可用的成员上，
        # 导致按地区分流的站点全部超时。用 fallback：按顺序取第一个健康成员；
        # 成员由组里已有的 filter 正则从剩余 proxies 算出，不写死名字，
        # 避免配置变更后出现悬空成员。
        | ($groups | map(select(.name == "美国")) | .[0]) as $us
        | ($groups | map(select(.name == "香港")) | .[0]) as $hk
        | (if $us == null then []
           else
             [ $all[] | select(is_local | not) | .name
               | select(test($us.filter // "^$")) ]
           end) as $usnames
        | (if $hk == null then []
           else
             [ $all[] | select(is_local | not) | .name
               | select(test($hk.filter // "^$")) ]
           end) as $hknames
        | ."proxy-groups" = ($groups | map(
            if has("proxies") then
              .proxies = [.proxies[] | select(. as $n | ($dropped | index($n) | not))]
              | (if (.proxies | length) == 0 then .proxies = ["DIRECT"] else . end)
            else . end
            | if .name == "美国" and ($usnames | length) > 0 then
                .type = "fallback"
                | del(."include-all", .filter, ."exclude-type")
                | .proxies = ($usnames + $hknames)
              else . end))
      ' "$workdir/mobile.json" > "$workdir/mobile.final.json"

      # 加密的手机端私有覆盖（miho-conf/mobile-extra.yaml.age）：rules 前置，
      # 其余键覆盖。放在这里而不是塞进 base，是为了不污染 --raw 产物。
      # 合并语义是浅覆盖，覆盖项不要写嵌套结构（如 dns），否则整段被顶掉。
      # append-proxies 是例外：追加到 proxies 之后，用来加单个 ET 代理而不
      # 整段顶掉原有条目。
      # remove/append-tun-route-exclude 同理：只改 route-exclude 列表，
      # 避免整体覆盖 tun（里面还有手机端适配的 stack/mtu 等）。
      # exclude-proxy-groups 把只给指定规则用的条目不收进 include-all 组，
      # 否则 url-test/地区组会对它做健康检查，显示策略失败。
      mobile_extra_rel="${mobileExtraRel}"
      if [ -n "$mobile_extra_rel" ]; then
        decrypt "$mobile_extra_rel" "$workdir/mobile-secret.yaml"
        yq -o=json '.' "$workdir/mobile-secret.yaml" > "$workdir/extra.secret.json"
        jq '
          . as $cfg
          | $extra[0] as $x
          | $cfg
          | .rules = (($x.rules // []) + ($cfg.rules // []))
          | .proxies = ((.proxies // []) + ($x["append-proxies"] // []))
          | .tun."route-exclude-address" = (
              ((.tun."route-exclude-address" // []) - ($x["remove-tun-route-exclude"] // []))
              + ($x["append-tun-route-exclude"] // [])
              | unique
            )
          | ($x["exclude-proxy-groups"] // []) as $ex
          | ."proxy-groups" = ((."proxy-groups" // []) | map(
              if (.["include-all"] // false) and (($ex | length) > 0) then
                .["exclude-filter"] = (
                  [.["exclude-filter"], ($ex | map("^" + . + "$") | join("|"))]
                  | map(select(. != null and . != ""))
                  | join("|")
                )
              else . end
            ))
          | . + ($x | del(
              .rules,
              .["append-proxies"],
              .["remove-tun-route-exclude"],
              .["append-tun-route-exclude"],
              .["exclude-proxy-groups"]
            ))
        ' --slurpfile extra "$workdir/extra.secret.json" \
          "$workdir/mobile.final.json" > "$workdir/mobile.secret.json"
        mv "$workdir/mobile.secret.json" "$workdir/mobile.final.json"
      fi

      idx=0
      for f in ''${mobile_extras[@]+"''${mobile_extras[@]}"}; do
        idx=$((idx + 1))
        yq -o=json '.' "$f" > "$workdir/extra.$idx.json"
        jq '
          . as $cfg
          | $extra[0] as $x
          | $cfg
          | .rules = (($x.rules // []) + ($cfg.rules // []))
          | .proxies = ((.proxies // []) + ($x["append-proxies"] // []))
          | .tun."route-exclude-address" = (
              ((.tun."route-exclude-address" // []) - ($x["remove-tun-route-exclude"] // []))
              + ($x["append-tun-route-exclude"] // [])
              | unique
            )
          | ($x["exclude-proxy-groups"] // []) as $ex
          | ."proxy-groups" = ((."proxy-groups" // []) | map(
              if (.["include-all"] // false) and (($ex | length) > 0) then
                .["exclude-filter"] = (
                  [.["exclude-filter"], ($ex | map("^" + . + "$") | join("|"))]
                  | map(select(. != null and . != ""))
                  | join("|")
                )
              else . end
            ))
          | . + ($x | del(
              .rules,
              .["append-proxies"],
              .["remove-tun-route-exclude"],
              .["append-tun-route-exclude"],
              .["exclude-proxy-groups"]
            ))
        ' --slurpfile extra "$workdir/extra.$idx.json" \
          "$workdir/mobile.final.json" > "$workdir/mobile.extra.json"
        mv "$workdir/mobile.extra.json" "$workdir/mobile.final.json"
      done

      yq -P "$workdir/mobile.final.json" > "$workdir/final.yaml"
      rm -f "$workdir/mobile.json" "$workdir/mobile.final.json"
    fi

    if [ "$to_stdout" -eq 1 ]; then
      cat "$workdir/final.yaml"
    else
      install -m 0600 "$workdir/final.yaml" "$out"
      {
        printf '已写出: %s\n' "$out"
        # 用 yq 计数：flow style 下的 "name": 与 block style 的 - name: 形式
        # 不同，用 grep 数会把同一批条目数成两倍或漏掉。
        printf '代理条目: %s 个\n' "$(yq -r '.proxies | length' "$workdir/final.yaml")"
        printf '代理组  : %s 个\n' "$(yq -r '."proxy-groups" | length' "$workdir/final.yaml")"
        printf '分流规则: %s 条\n' "$(yq -r '.rules | length' "$workdir/final.yaml")"
        printf '适配模式: %s\n' "$([ "$raw" -eq 1 ] && echo '原样（Linux）' || echo '移动端')"
        printf '注意: 含明文凭据且权限 600；对外投递请用 handoff\n'
        # 接收方要解密，先把取私钥的命令给出来。这不含敏感值，可直接转发。
        printf '取私钥: clan vars get zen14 handoff-key/secret-key\n'
      } >&2
    fi
  '';

  meta = {
    description = "导出完整 Clash 配置（与运行时同一渲染管线）";
    mainProgram = "clash-export";
  };
}
