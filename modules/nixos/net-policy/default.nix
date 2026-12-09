# 代理**不变量**的单一事实源（single source of truth）。
#
# ── 为什么需要这个模块 ────────────────────────────────────────────────
#
# 本机有三种互斥的代理客户端（miho=mihomo / sib=sing-box / dae=eBPF），
# schema 各不相同。而「不管用哪个客户端都必须成立」的规则，过去是在每个
# 客户端的配置里各写一份：miho 的写在 nix（miho/build-node-extra-config.nix），
# sib / dae 的写在 age 密文里。
#
# 结果不是「可能会漂」，而是**已经漂了**（2026-10-26 实测 zen14）：
#   · route-exclude 地址：sib 有 9 条，miho 只有 7 条 —— miho 缺
#     10.3.12.0/22（world 节点 VPC 子网）和 10.246.0.0/16（cilium overlay）；
#   · NTP 直连规则：miho 有，sib 没有。
# 而且密文里那两份既不能 review、也没有 diff 历史，靠人记不可能对齐。
#
# ── 本模块只声明「要什么」 ────────────────────────────────────────────
#
# 各客户端模块自己把声明渲染成自己的语法。本模块不写客户端的配置文件，
# 但确实会**读**两个客户端导出的路径（sib.configPath / services.mihomo.configFile）
# 做运行时自检 —— 否则同一个文件名要在两处各写一份，重命名时会静默漂开
# （实测踩过：自检报「配置不存在」，真实原因只是文件名叫法不同）。
# 除了这两个只读路径，不引用任何客户端的其他选项。
#   · miho → extraConfig 的 `rules` / `tun.route-exclude-address`
#   · sib  → `route.rules` 前插 / `inbounds[tun].route_exclude_address`
#   · dae  → **未接入**，见 modules/nixos/dae 顶部注释（该客户端当前不可用）
#
# 切换客户端时不需要搬运任何东西：不变量根本不在客户端配置里。
#
# 运行时还有 net-policy-check.service 核对「真正生效的配置里确实有这些条目」
# —— 验结果，不验文本：它能抓住「合并脚本静默失效」这类最难发现的问题。
{
  config,
  inputs,
  lib,
  namespace,
  pkgs,
  ...
}:
let
  cfg = config.${namespace}.netPolicy;

  mysecrets = inputs.mysecrets;

  # 敏感 CIDR 的占位符。真实地址在 nix-secrets 的 net-policy-addresses.json.age
  # 里，由各客户端的 prepare 阶段展开——原因：nix-config 是公开仓库，而这些
  # 地址（公网中转 VPS、自建 apiserver）一旦写进 nix 就同时泄漏到两处：
  #   · GitHub（永久留痕，抹不掉）
  #   · 0644 的 /nix/store（实测 mihomo-extra.yaml 里 nobody 可读 IP-CIDR 规则）
  #
  # token 名 = __NETPOLICY_<密文键>__，客户端从 token 本身推出要取密文的哪个
  # 键（去首尾包装即可），因此不用在 4 处同步一张映射表。
  # token 不是合法 CIDR，忘展开时 sing-box check / mihomo 都会直接报错，
  # 不存在「带着占位符静默跑」这种失败模式（对比密码占位符那次 419）。
  addressTokens = {
    directCidrs = "__NETPOLICY_directCidrs__";
    cnCidrs = "__NETPOLICY_cnCidrs__";
    directDomains = "__NETPOLICY_directDomains__";
    usDomains = "__NETPOLICY_usDomains__";
  };

  # 去重后的一份完整地址表：loopback 与网段之间可能重复（当前没有，但不该靠人保证）。
  allAddresses = lib.unique (cfg.bypassProxyLoopback ++ cfg.bypassProxyCidrs);

  # fakeip 段：本地伪造的地址，只有客户端自己知道它对应哪个域名。
  #
  # 它一旦作为**目标**离开本机就必然失败：出口拿到 198.18.x 只能照原样 send_to，
  # 而 198.18.0.0/15 是 RFC 2544 的测试段，任何出口都路由不到。
  #
  # 实测（2026-12-09）：系统解析器被 tun 接管后，任何本地解析都返回 fakeip，于是
  # 「应用 → 本机代理」这一段里只要有一跳把域名还原丢了（实测 sib 交给下一跳的是
  # 域名，服务端收到的却是 198.18.0.4），每周上百条无效隧道流量就出现了：
  #   tuic-server: UDP send failed target=198.18.0.4:3478 error=Operation not permitted
  # 这类包没有任何正确出路，所以在这里兜底 reject —— 本机立刻失败，不进隧道、不刷日志。
  #
  # 放在所有规则最前面：它是地址层面的不变量，与分流策略无关。域名被正确还原时
  # 目标是域名，ip_cidr 不匹配，所以正常流量完全不受影响。
  fakeipRanges = [ "198.18.0.0/15" ] ++ lib.optional (cfg.fakeipInet6Range != null) cfg.fakeipInet6Range;

  # 期望值快照：给运行时自检用（避免脚本里再抄一遍常量）。
  expectedJson = (pkgs.formats.json { }).generate "net-policy-expected.json" {
    ports = map toString cfg.bypassProxyPorts;
    inherit (cfg) bypassProxyAddresses;
  };

  mihoEnabled = config.${namespace}.miho.enable or false;
  sibEnabled = config.${namespace}.sib.enable or false;

  # ── 分流规则的方言渲染 ────────────────────────────────────────────
  # 规则本身只声明「匹配什么 → 走哪个出站 tag」，两家客户端各自方言在这里生成：
  #   sib  → route.rules 的对象数组（ip_cidr / domain_suffix / ip_is_private / rule_set）
  #   miho → "TYPE,value,target[,no-resolve]" 字符串数组
  # 规则集名字两边不同（geosite-x/geoip-x 与 x_domain/x_ip），映射也在这里，
  # 调用方不需要知道任何一家的拼写。
  asList = v: if builtins.isList v then v else [ v ];

  # 不写 no-resolve 时：IP 类规则默认加（域名连接不必为了判 IP 先解析一次）。
  wantsNoResolve =
    r: if r.noResolve == null then (r.match == "ip-cidr") else r.noResolve;

  sibRule =
    r:
    if r.match == "ip-cidr" then
      {
        ip_cidr = asList r.value;
        outbound = r.target;
      }
    else if r.match == "domain-suffix" then
      {
        domain_suffix = asList r.value;
        outbound = r.target;
      }
    else if r.match == "private" then
      {
        ip_is_private = true;
        outbound = r.target;
      }
    else if r.match == "rule-set" then
      {
        rule_set = [ (if r.kind == "ip" then "geoip-${r.set}" else "geosite-${r.set}") ];
        outbound = r.target;
      }
    else
      throw "net-policy: 未知 match ${r.match}";

  # miho 一个语义条目可能展开成多条（每个 CIDR / 域名一条字符串）。
  mihoRule =
    r:
    if r.match == "ip-cidr" then
      map (
        c: "IP-CIDR,${c},${r.target}${lib.optionalString (wantsNoResolve r) ",no-resolve"}"
      ) (asList r.value)
    else if r.match == "domain-suffix" then
      map (d: "DOMAIN-SUFFIX,${d},${r.target}") (asList r.value)
    else if r.match == "private" then
      [ "RULE-SET,private_ip,${r.target},no-resolve" ]
    else if r.match == "rule-set" then
      [
        "RULE-SET,${
          if r.mihoSet != "" then
            r.mihoSet
          else if r.kind == "ip" then
            "${r.set}_ip"
          else
            "${r.set}_domain"
        },${r.target}"
      ]
    else
      throw "net-policy: 未知 match ${r.match}";

  # 只有一条「生效中的客户端」需要核对；两个都没开（例如临时停机维护）就不建这个单元。
  # 运行时断言：存在带 `~.` 的接口，且它的 DNS 是本机/私网地址。
  #
  # 背景（2026-10-27）：resolved-dns-no-plaintext 的 dispatcher 对任何接口
  # 一律覆盖，把 sing-box 自己宣告的 tun DNS（172.19.0.2）改成了公网 DoT。
  # 后果是 fakeip 完全失效：域名解析成真实 IP，命中「非内网 → 直连」规则，
  # 本该走代理的流量变成直连超时。当时日志里没有任何错误，只有超时。
  #
  # fakeip 是本地生成的地址，只有客户端自己是它的 owner，所以这不是「被抢走的系统 DNS」。
  # 参考：https://github.com/SagerNet/sing-box/issues/3878
  tunDnsCheck = ''
    found=0
    for iface in /sys/class/net/*; do
      dev=''${iface##*/}
      case "$(${pkgs.systemd}/bin/resolvectl domain "$dev" 2>/dev/null)" in
        *"~."*) found=1 ;;
        *) continue ;;
      esac
      dns="$(${pkgs.systemd}/bin/resolvectl dns "$dev" 2>/dev/null | sed -E 's/^[^:]+: *//')"
      for d in $dns; do
        ip=''${d%%#*}
        case "$ip" in
          127.*|10.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|192.168.*|fd*|fe80:*|::1) ;;
          *)
            echo "net-policy: 接口 $dev 带 ~. 路由域，但 DNS 指向公网地址 $d" >&2
            echo "net-policy: 代理 tun 必须用代理自己的 DNS（私网/回环），否则 fakeip 失效、域名会被判定直连" >&2
            bad=1
            ;;
        esac
      done
    done

    if [ "$found" = 0 ]; then
      echo "net-policy: 没有任何接口声明 ~. 路由域 —— 代理在跑，却没接管系统 DNS" >&2
      echo "net-policy: 后果：查询走物理网卡的 DoT 上游，fakeip 失效、域名规则只能靠嗅探兜、查询内容对国内递归可见" >&2
      echo "net-policy: 建立者是 sib（tun.dns_mode=native/hijack）或 mihomo-dns-owner.service，先看对应单元是否起来" >&2
      bad=1
    fi
  '';

  # 同一件事的两种方言拼写，直接插进下面的断言脚本。
  realAddressGeositesMiho = map (g: "geosite:${g}") (lib.attrNames cfg.dnsRealAddressGeosites);
  realAddressGeositesSib = lib.attrValues cfg.dnsRealAddressGeosites;

  clientCheck =
    if mihoEnabled then
      {
        unit = "mihomo.service";
        prepareUnit = "mihomo-prepare-config.service";
        # mihomo 不写 per-link 配置，靠这个单元补；自检要排在它之后。
        dnsOwnerUnit = "mihomo-dns-owner.service";
        script = ''
          set -euo pipefail

          cfg=${config.services.mihomo.configFile}
          [ -s "$cfg" ] || { echo "net-policy: $cfg 不存在（mihomo 还没生成配置？）" >&2; exit 1; }

          # 期望值文件必须存在：否则下面的 for 循环会拿到空列表、直接"通过"，
          # 变成静默假绿（实测踩过：jq 报错但脚本 exit 0）。
          exp=${expectedJson}
          [ -s "$exp" ] || { echo "net-policy: 期望值文件 $exp 不存在" >&2; exit 1; }
          ports="$(jq -r '.ports[]' "$exp")"
          addrs="$(jq -r '.bypassProxyAddresses[]' "$exp")"

          rules="$(yq -o=json -I=0 '.rules' "$cfg")"
          excl="$(yq -o=json -I=0 '.tun.route-exclude-address' "$cfg")"

          bad=0
          for p in $ports; do
            jq -e --arg r "DST-PORT,$p,直连" 'index($r) != null' <<<"$rules" >/dev/null \
              || { echo "net-policy: miho 缺分流规则 DST-PORT,$p,直连" >&2; bad=1; }
          done
          for a in $addrs; do
            jq -e --arg a "$a" 'index($a) != null' <<<"$excl" >/dev/null \
              || { echo "net-policy: miho 的 tun.route-exclude-address 缺 $a" >&2; bad=1; }
          done

          # fake-ip-filter 只说「要真实地址」，nameserver-policy 才说「谁给」。
          flt="$(yq -o=json -I=0 '(.dns["fake-ip-filter"] // [])' "$cfg")"
          pol="$(yq -o=json -I=0 '(.dns["nameserver-policy"] // {})' "$cfg")"
          for g in ${lib.concatStringsSep " " realAddressGeositesMiho}; do
            jq -e --arg k "$g" 'index($k) != null' <<<"$flt" >/dev/null \
              || { echo "net-policy: miho 的 dns.fake-ip-filter 缺 $g" >&2; bad=1; }
            jq -e --arg k "$g" 'has($k)' <<<"$pol" >/dev/null \
              || { echo "net-policy: miho 的 dns.nameserver-policy 缺 $g —— 这个域名要真实地址，真实地址却只能经代理拿到" >&2; bad=1; }
          done

          ${tunDnsCheck}
          exit $bad
        '';
      }
    else if sibEnabled then
      {
        unit = "sib.service";
        prepareUnit = "sib-prepare-config.service";
        script = ''
          set -euo pipefail

          cfg=${config.${namespace}.sib.configPath}
          [ -s "$cfg" ] || { echo "net-policy: $cfg 不存在（sib 还没生成配置？）" >&2; exit 1; }

          exp=${expectedJson}
          [ -s "$exp" ] || { echo "net-policy: 期望值文件 $exp 不存在" >&2; exit 1; }
          ports="$(jq -r '.ports[]' "$exp")"
          addrs="$(jq -r '.bypassProxyAddresses[]' "$exp")"

          bad=0
          for p in $ports; do
            jq -e --argjson p "$p" '
              [ .route.rules[]
                | select(.port != null)
                | select((.port | if type == "array" then . else [ . ] end) | index($p))
                | select((.outbound // "") == "直连" or (.action // "") == "direct")
              ] | length > 0' "$cfg" >/dev/null \
              || { echo "net-policy: sib 缺 port $p 的直连规则" >&2; bad=1; }
          done
          for a in $addrs; do
            jq -e --arg a "$a" '
              [ .inbounds[] | select(.type == "tun") | (.route_exclude_address // [])[] ]
              | index($a) != null' "$cfg" >/dev/null \
              || { echo "net-policy: sib 的 tun.route_exclude_address 缺 $a" >&2; bad=1; }
          done

          # 同一条不变量：dns.rules 必须有指向 dns-direct 的 rule_set 覆盖这些类目。
          for g in ${lib.concatStringsSep " " realAddressGeositesSib}; do
            jq -e --arg s "$g" '
              [ .dns.rules[]
                | select((.server // "") == "dns-direct")
                | (.rule_set // [])[] ]
              | index($s) != null' "$cfg" >/dev/null \
              || { echo "net-policy: sib 的 dns.rules 缺 $g → dns-direct —— 这个域名要真实地址，真实地址却只能经代理拿到" >&2; bad=1; }
          done

          ${tunDnsCheck}
          exit $bad
        '';
      }
    else
      null;

  # 建立 DNS 所有权的单元（可能没有：sib 由 sing-box 自己写）。
  dnsOwnerUnit =
    if clientCheck == null then null else (clientCheck.dnsOwnerUnit or null);
in
{
  options.${namespace}.netPolicy = {
    bypassProxyPorts = lib.mkOption {
      type = with lib.types; listOf port;
      default = [
        123
        # STUN / TURN：探测本机公网映射的 UDP。
        #   · 经代理出去，应用拿到的是出口地址，而出口不接收入向连接，P2P 反而
        #     更不通 —— 语义上就不该走代理；
        #   · 实测 2026-12-09：这类流量被送到只有 v6 出口的节点上，每包一条
        #     `UDP send failed: Operation not permitted`，每小时几百条；
        #   · 它还是 fakeip 泄漏的载体：应用拿 198.18.x 当目标，同一 UDP 关联里
        #     后续报文不再走 fakeip 反查，假地址被原样送到出口。
        # 按端口直连一次解决三件事：能拿到真实映射、不产生无效隧道流量、
        # 假地址不再有机会进隧道。
        3478
        5349
        19302
        19305
        19307
        19309
      ];
      description = ''
        目标端口命中这些值的流量**永不进代理**。

        当前只有 123（NTP）：校时一旦经代理出境，就变成「时钟准不准取决于代理
        节点是否活着」。2026-10-26 实测 nova13 因此偏了 45 分钟（开机 27 小时
        没有一次成功 step），并让当天的事故复盘差点被日志时间戳带偏。

        STUN/TURN（3478、5349、19302、19305、19307、19309）同理且更直接：
        这类流量的目的就是「知道自己被 NAT 成了什么样」，走代理得到的是出口的
        地址，而出口不接收入向连接，等于既测不出可用的映射、又白烧一条隧道。
      '';
    };

    forcedProxySocksPort = lib.mkOption {
      type = lib.types.nullOr lib.types.port;
      default = null;
      description = ''
        强制走代理的旁路 socks 端口（null = 不启用）。

        与 bypassProxyPorts 是相反方向的两件事：那个是「这个端口的流量别进代理」，
        这个是「这个端口收到的流量固定走 forcedProxyOutbound，完全不看 rules」。

        为什么需要独立端口而不是改 rules：rules 把代理服务器自身的地址判成直连
        （这是必须的 —— 客户端连节点时再被套一层会踩 fakeip 自指），于是经 7890
        访问节点地址永远是直连，节点某个地址族被封时就没了可用路径。
        同一个目标地址存在两种相反意图，只能靠入站端口区分。

        实测 2026-10-27：某节点 v4 的 22 端口直连超时，经旁路端口可正常登录。
      '';
    };

    forcedProxyOutbound = lib.mkOption {
      type = lib.types.str;
      default = "自动选择";
      description = ''
        旁路端口（forcedProxySocksPort）固定的出站，写代理组名或节点名。
        必须与节点清单里的名字完全一致，否则客户端启动时报错。

        默认用「自动选择」（url-test）而不是写死某个地区：旁路端口的用途是
        「节点某地址族被封时的备用路径」，哪个节点通就走哪个，不该押注单点。
        注意这里必须写代理组/节点名，不能写 direct 之类的内置出站 —— 那就失去意义了。
      '';
    };

    bypassProxyCidrs = lib.mkOption {
      type = with lib.types; listOf str;
      default = [
        # ── 只放「协议常量」，不放集群拓扑事实 ──────────────────────
        # 这些包如果被 TUN 劫持，症状离真因很远（历史上都踩过）：
        #   · ET 把自己的虚拟地址当 P2P 候选广播 → 自指链路 → 100% 丢包
        #   · cilium vxlan 端点（节点 InternalIP）进代理 → 跨节点 pod 全断
        #     → 解析不了 kube-dns → build pod ImagePullBackOff
        #
        # 为什么不再逐条列集群网段（2026-10-28 改）：那些是**拓扑事实**，
        # 存在本仓库之外的 k8s 里（serviceCIDR / podCIDR / VPC 子网），写在这里
        # 必然漂 —— 实测已漂两次：10.96.0.0/12 与 10.244.0.0/16 是旧集群残值，
        # 而当前集群的 serviceCIDR 10.112.0.0/12 从未在列表里。
        # 私有段是协议常量，不随集群重建变化，且覆盖全部集群内目标。
        # 需要「私网目标走代理」时用 forcedProxySocksPort 旁路端口，不要改这里。
        "10.0.0.0/8" # RFC1918：pod/service CIDR、ET overlay、云 VPC 都在其中
        "100.64.0.0/10" # CGNAT（Tailscale 类段）
        "169.254.0.0/16" # link-local：云 metadata、VPC 内网地址
        "172.16.0.0/12" # RFC1918：含 sing-box 自己的 tun 网关段 172.19.0.0/30
        "192.168.0.0/16" # RFC1918：家里 LAN
        "127.0.0.0/8"
      ];
      description = ''
        这些目标网段永不进代理 —— 由本机路由表负责送达。
        只放协议常量：集群拓扑事实（serviceCIDR/podCIDR/VPC）不进这里，
        否则集群重建后必然漂（已发生过两次）。
      '';
    };

    bypassProxyLoopback = lib.mkOption {
      type = with lib.types; listOf str;
      default = [
        "127.0.0.2/32"
        "127.0.0.3/32"
      ];
      description = ''
        tcp-forward 的 loopback 监听地址（test-mysql@127.0.0.2、prod-mysql@127.0.0.3）。
        不排除 → 本机连不上自己的转发端口。
      '';
    };

    bypassProxyAddresses = lib.mkOption {
      type = with lib.types; listOf str;
      internal = true;
      readOnly = true;
      default = allAddresses;
      description = "loopback + 网段去重后的完整地址表，供各客户端渲染器使用。";
    };

    # ── 分流规则的单一事实源 ──────────────────────────────────────
    #
    # 过去这份主干在两个客户端的 age 密文里各写一份（sib 25 条 / miho 29 条）。
    # 2026-10-27 实测：sib 有的 4 条直连例外（两个 xray CDN 入口域名、
    # 两台中转 VPS 的 /32）miho 根本没有 —— 切到 miho 时访问这些目标的流量会
    # 进代理组（回环风险），而两份密文都不可 review、没有 diff 历史。
    #
    # 这里只声明「匹配什么 → 走哪个出站 tag」，顺序即优先级；客户端方言由
    # sibRules / mihoRules 两个只读选项渲染。密文里不应再手写分流规则。
    rules = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            match = lib.mkOption {
              type = lib.types.enum [
                "ip-cidr"
                "domain-suffix"
                "private"
                "rule-set"
              ];
              description = "匹配类型；private = 内网地址（两家各有原生写法）。";
            };
            value = lib.mkOption {
              type = lib.types.either lib.types.str (lib.types.listOf lib.types.str);
              default = "";
              description = "ip-cidr 的 CIDR / domain-suffix 的域名；rule-set 时留空。";
            };
            set = lib.mkOption {
              type = lib.types.str;
              default = "";
              description = "rule-set 的语义名（如 github、cn），各家拼法由渲染器补全。";
            };
            kind = lib.mkOption {
              type = lib.types.enum [
                "domain"
                "ip"
                ""
              ];
              default = "";
              description = "rule-set 属于域名类还是 IP 类。";
            };
            mihoSet = lib.mkOption {
              type = lib.types.str;
              default = "";
              description = "miho 侧 provider 名与命名规则不一致时在这里覆盖（如 geolocation-!cn）。";
            };
            target = lib.mkOption {
              type = lib.types.str;
              description = "出站 tag，必须与客户端配置里的 outbound / 策略组名一致。";
            };
            noResolve = lib.mkOption {
              type = lib.types.nullOr lib.types.bool;
              default = null;
              description = "null = IP 类规则自动加 no-resolve；其他类型默认不加。";
            };
          };
        }
      );
      default = [
        # 直连例外：访问这些目标绝不能进代理，否则自指回环。
        #
        # 地址与域名都是敏感数据（自有域名、公网中转 VPS、自建 apiserver），
        # 这里只留 token，真值由 prepare 阶段从 net-policy-addresses.json.age
        # 展开（见 let 里的 addressTokens）。
        #
        # 第一条是 xray-client 的 CDN 入口域名（上下行分离用），进代理就会
        # 自指：代理走的又是这个入口。
        {
          match = "domain-suffix";
          value = addressTokens.directDomains;
          target = "直连";
        }
        {
          match = "ip-cidr";
          value = addressTokens.directCidrs;
          target = "直连";
        }

        # 定向网段。地址同样敏感，走 token。
        {
          match = "ip-cidr";
          value = addressTokens.cnCidrs;
          target = "国内";
        }

        # 指定出口。
        #
        # 这里不能写 youtube.com：domain_suffix 会抢在下面的 geosite-youtube 之前
        # 命中，YouTube 组（selector）从此收不到任何主域名流量。实测删之前
        # www.youtube.com / youtube.com / m.youtube.com 全走“美国”，只有 youtu.be
        # 能落到 geosite-youtube。把某站固定到某出口前先确认它没有专属 rule-set，
        # 否则就是用一条宽规则覆盖掉一整组。
        #
        # 公开服务域名可以直接写在 nix 里；自有域名走 token。
        {
          match = "domain-suffix";
          value = [
            "huggingface.co"
            "codeberg.org"
            "grok.com"
            "x.ai"
            "chatgpt.com"
            "opencode.ai"
          ] ++ [ addressTokens.usDomains ];
          target = "美国";
        }

        # 内网一律直连（必须排在所有域名规则集之前，否则内网域名会被 rule-set 抢走）。
        {
          match = "private";
          target = "直连";
        }

        # 域名规则集：顺序即优先级。
        {
          match = "rule-set";
          set = "github";
          kind = "domain";
          target = "Github";
        }
        {
          match = "rule-set";
          set = "twitter";
          kind = "domain";
          target = "Twitter";
        }
        {
          match = "rule-set";
          set = "youtube";
          kind = "domain";
          target = "YouTube";
        }
        {
          match = "rule-set";
          set = "google";
          kind = "domain";
          target = "Google";
        }
        {
          match = "rule-set";
          set = "telegram";
          kind = "domain";
          target = "Telegram";
        }
        {
          match = "rule-set";
          set = "netflix";
          kind = "domain";
          target = "NETFLIX";
        }
        {
          match = "rule-set";
          set = "bilibili";
          kind = "domain";
          target = "哔哩哔哩";
        }
        {
          match = "rule-set";
          set = "bahamut";
          kind = "domain";
          target = "巴哈姆特";
        }
        {
          match = "rule-set";
          set = "spotify";
          kind = "domain";
          target = "Spotify";
        }
        # 境外对象存储例外：build 节点把镜像推到 SG 桶（registry-sg-upstream →
        # cos.ap-singapore.myqcloud.com）。geosite-cn 按「公司」收录 myqcloud.com，
        # 于是这条流量被判成「国内」走直连。2026-10-28 实测：直连上行到 5–6MB 后
        # 再无 ACK（rwnd_limited 99.9%、backoff 8、lastrcv 200s+），COS 侧报
        # UserNetworkTooSlow → registry 500 → buildkit 重试 → 416 invalid content
        # range；同一条 40MB 上传改走代理 8.6s 完成。必须排在下面的 rule-set cn 之前。
        {
          match = "domain-suffix";
          value = [ "cos.ap-singapore.myqcloud.com" ];
          target = "自动选择";
        }
        {
          match = "rule-set";
          set = "cn";
          kind = "domain";
          target = "国内";
        }
        # 非中国域名 → 代理。注意它排在 cn 域名之后、cn IP 之前：域名优先于 IP，
        # 所以「不在 geosite-cn 里的国内小站」会被送进代理，这是有意的取舍。
        {
          match = "rule-set";
          set = "geolocation-!cn";
          kind = "domain";
          mihoSet = "geolocation-!cn";
          target = "其他";
        }

        # IP 规则集。
        {
          match = "rule-set";
          set = "google";
          kind = "ip";
          target = "Google";
        }
        {
          match = "rule-set";
          set = "netflix";
          kind = "ip";
          target = "NETFLIX";
        }
        {
          match = "rule-set";
          set = "telegram";
          kind = "ip";
          target = "Telegram";
        }
        {
          match = "rule-set";
          set = "twitter";
          kind = "ip";
          target = "Twitter";
        }
        {
          match = "rule-set";
          set = "cn";
          kind = "ip";
          target = "国内";
        }
      ];
      description = ''
        分流规则主干（单一事实源）。顺序即优先级；只写语义，方言由模块渲染。
        改这里会同时影响 sib 与 miho，两边不可能再漂。
      '';
    };

    final = lib.mkOption {
      type = lib.types.str;
      default = "其他";
      description = ''
        兜底出站 tag。sib 落到 route.final，miho 由模块在**最后**补一条 MATCH
        （不在 mihoRules 里输出 —— 否则 extraConfig 追加的规则会落在 MATCH 之后，
        永远匹配不到）。
        放在这里而不是密文里：兜底策略是「不管用哪个客户端都必须成立」的不变量。
      '';
    };

    # ── fakeip v6 闸门 ────────────────────────────────────────────────
    #
    # null（默认）= AAAA 查询不返回 fakeip v6 → 应用侧拿不到 v6 地址，全走 IPv4。
    # 这不是「没配」，是有意的取舍：打开后所有代理域名会优先拿 v6 地址、流量从
    # 节点 v6 出站，而分流的 v6 侧完全依赖 geoip-* 规则集是否覆盖 v6 段。
    #
    # 设成 CIDR 才打开。已知前提：
    #   1. 本机不需要公网 IPv6 —— fakeip 是本地生成的地址，出口在节点那边。
    #      只需该段的路由指向 TUN（auto_route 下 sing-box 自己加）。
    #   2. 该段不能被本机真实地址占用（查 `ip -6 addr` 与 `ip -6 route`）。
    #   3. 避开 sing-box 的 `ip_is_private → 直连` 规则：ULA（fc00::/7）有被这条
    #      规则当成内网直连的风险。打开后必须实测「fakeip v6 目标的日志走的是
    #      代理出站而不是 direct」—— 这一条实测过才算真的能用。
    fakeipInet6Range = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      defaultText = lib.literalExpression "null（关闭）";
      description = "fakeip 的 IPv6 段；null 表示应用侧不使用 IPv6。";
    };

    # fakeip 排除表里的域名必须能不经代理解析；两家类目名不同，所以要显式映射。
    dnsRealAddressGeosites = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        "private" = "geosite-private";
        "category-ntp" = "geosite-ntp";
      };
      description = ''
        必须拿到真实地址、因而必须能不经代理解析的 geosite 类目
        （键 = mihomo 侧 `geosite:` 后的名字，值 = sing-box rule_set 标签）。
        每个类目都会同时进入 fakeip 排除表与直连解析策略。
      '';
    };

    # 敏感地址的占位符与解密后路径。客户端 prepare 用它们把 render 出来
    # 的 token 展开成真实 CIDR。从这里取而不是在客户端里硬编码 token 名，
    # 否则改一个字符串要在 4 处同步。
    addressTokens = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      internal = true;
      readOnly = true;
      default = addressTokens;
      description = "敏感 CIDR 的占位符（键：directCidrs / cnCidrs）。";
    };

    # ── 代理入口：客户端与服务器之间的链路必须绕开代理自己 ────────────
    #
    # 两条不变量，这里只声明 token，真值在 net-policy-addresses.json.age：
    #   · dnsDirectDomainTokens —— 这些域名必须用真实上游解析，不能被 fakeip 改写
    #   · tunnelExcludeTokens   —— 这些地址永不进 TUN，代理客户端连服务器本身直出
    #
    # 为什么两条都要（实测 2026-10-27）：
    #   客户端用域名连服务器，经系统 DNS(sing-box) 拿到 fakeip 假地址；连接被
    #   TUN 反查回域名，命中 final 走代理 → 握手被塞进另一个代理的 UDP 通道
    #   → 每 500ms 重连一次，节点永久不可用。
    #
    #   只修 DNS 不够：客户端也可能拿到真实地址（resolved 缓存），那时目标是 IP
    #   字面量，域名规则匹配不到，包照样进 TUN 绕一圈（表现为「首次连上、握手偶发
    #   超时」）。实测另一台客户端进程就是这样。
    #   只修 TUN 排除也不够：应用侧拿到的仍是 fakeip，语义上依然是代理流量，且
    #   fakeip 反查会多绕一层 netfilter。
    #
    # 两条闸门同时关死，客户端与服务器之间才是一条干净的直连链路。
    dnsDirectDomainTokens = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      internal = true;
      readOnly = true;
      default = [ addressTokens.directDomains ];
      description = "必须真实解析的域名（token，prepare 阶段展开）。";
    };

    tunnelExcludeTokens = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      internal = true;
      readOnly = true;
      default = [ addressTokens.directCidrs ];
      description = "永不进 TUN 的地址（token，prepare 阶段展开）。";
    };

    addressTokenFile = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      default = config.age.secrets."net-policy-addresses".path;
      description = "net-policy-addresses 解密后的路径（含 directCidrs / cnCidrs）。";
    };

    # 合并后的直连地址表：密文里的手工条目 + 节点清单里的 server/server6。
    # 由启用的客户端在 prepare 阶段写出（sib / miho 各一次），消费方是下面那条
    # v6 白名单规则。
    #
    # 为什么不直接读 addressTokenFile：那份只有手工维护的条目，节点地址是运行时
    # 才由 lib/proxy-nodes.jq 并进去的。读原始表会漏掉「地址只存在于节点清单」
    # 的一整类目标 —— SSH 目标、监控目标通常就是这一类（2026-12-02：某台机器的
    # 地址本身是两个 HK 节点的 server，于是被 TUN 的 9000 规则黑洞，ssh 直接
    # 报 Network is unreachable）。
    directCidrsArtifact = lib.mkOption {
      type = lib.types.str;
      internal = true;
      readOnly = true;
      default = "/run/net-policy/addresses.json";
      description = "客户端 prepare 写出的合并直连地址表（含节点地址）。";
    };

    # 渲染产物：客户端模块直接用，不再自己拼规则。
    sibRules = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      internal = true;
      readOnly = true;
      default = [
        {
          ip_cidr = fakeipRanges;
          action = "reject";
        }
      ] ++ [
        {
          port = cfg.bypassProxyPorts;
          outbound = "直连";
        }
      ] ++ map sibRule cfg.rules;
      description = "sing-box 方言的 route.rules（含 bypassProxyPorts 的直连规则）。";
    };

    mihoRules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      internal = true;
      readOnly = true;
      default = map (c: "IP-CIDR,${c},REJECT,no-resolve") fakeipRanges
        ++ map (p: "DST-PORT,${toString p},直连") cfg.bypassProxyPorts
        ++ lib.concatMap mihoRule cfg.rules;
      description = ''
        mihomo 方言的 rules 字符串数组（含 bypassProxyPorts 的直连规则）。
        不包含兜底 MATCH —— 它必须由消费方拼在最后一条，见 final 的说明。
      '';
    };
  };

  config = lib.mkIf (clientCheck != null) {
    # 合并地址表的目录由此处声明：两个客户端只负责往里写文件，不各自造目录
    # （各写一次会出现 0755 / 0700 两种权限，且路径所有权说不清）。
    systemd.tmpfiles.rules = [
      "d ${dirOf cfg.directCidrsArtifact} 0700 root root -"
    ];

    # 敏感地址表。声明在这里而不是在两个客户端里，是因为 sib 与 miho 要读
    # 同一份文件 —— 各声明一次会撞同名 secret 选项。
    age.secrets."net-policy-addresses" = {
      file = "${mysecrets}/net-policy-addresses.json.age";
    };

    # IPv6 版的 route-exclude。
    #
    # miho 的 tun 开了 strict-route 且没有 inet6-address 时，会加一条
    # `ip -6 rule ... unreachable`（优先级 9000）挡住整机 v6，防泄漏。
    # 这条规则排在 main 前面，`tun.route-exclude-address` 管不到它——
    # 结果是直连清单里的 v6 服务器地址（SSH、监控）全被黑洞。
    #
    # 这里把合并地址表里的 v6 条目镜像成优先级 8999 的 lookup main 规则：
    # 只放行清单内的地址，其余 v6 仍然被 9000 挡住，防泄漏不受影响。
    #
    # 数据源必须是 directCidrsArtifact（手工条目 + 节点地址），不是原始密文表：
    # 后者没有节点地址，会让「本身就是代理节点的机器」整台不可达。
    systemd.services.net-policy-v6-bypass = {
      description = "Keep direct IPv6 destinations routable outside the TUN";
      wantedBy = [ "multi-user.target" ];
      # 依赖 prepare 单元：合并地址表由它写出，只依赖客户端单元在「只重部署
      # prepare」时会读到旧文件或缺失文件。
      wants = [
        clientCheck.unit
        clientCheck.prepareUnit
      ];
      after = [
        clientCheck.unit
        clientCheck.prepareUnit
      ];
      # 客户端重启会重建它自己的规则（含 9000），这里跟着重建一次。
      partOf = [ clientCheck.unit ];
      path = with pkgs; [
        coreutils
        iproute2
        jq
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -eu
        # 缺失即失败，不退化成「空清单也算通过」的假绿。
        src=${cfg.directCidrsArtifact}
        if [ ! -s "$src" ]; then
          echo "net-policy: 合并地址表 $src 不存在（客户端 prepare 没写出它？）" >&2
          exit 1
        fi
        while ip -6 rule del priority 8999 2>/dev/null; do :; done
        jq -r '.directCidrs[] | select(test(":"))' "$src" |
          while read -r cidr; do
            ip -6 rule add to "$cidr" lookup main priority 8999
          done
        # 自检：少一条就让单元变红，别静默留下一个黑洞地址。
        missing=0
        for cidr in $(jq -r '.directCidrs[] | select(test(":"))' "$src"); do
          # ip 对 /128 会省略前缀，比较前先归一化。
          probe="''${cidr%/128}"
          ip -6 rule show | grep -qF "to $probe " || { echo "缺少 8999 规则：$cidr" >&2; missing=1; }
        done
        [ "$missing" -eq 0 ]
      '';
    };

    systemd.services.net-policy-check = {
      description = "Verify proxy bypass invariants against the live client config";
      wantedBy = [ "multi-user.target" ];
      # wants/after 而不是 requires：客户端起不来时不连累这个单元变红，
      # 它自己会因为配置文件不存在而失败（错误信息更直接）。
      # dnsOwnerUnit 建立 `~.`，抢在它前面跑会把「还没接管」误判成缺作用域。
      wants = [ clientCheck.unit ] ++ lib.optional (dnsOwnerUnit != null) dnsOwnerUnit;
      after = [ clientCheck.unit ] ++ lib.optional (dnsOwnerUnit != null) dnsOwnerUnit;
      path = with pkgs; [
        coreutils
        jq
        yq-go
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # 客户端（sib/mihomo）重启时，systemd-resolved 处理 tun 的 `~.` 公告是
        # 异步的：`after=` 只保证进程起来了，不保证公告已被 resolved 落库。断言
        # 抢在中间跑就会把「还没接管」误报成「从未接管」，而它同时还会让
        # `nixos-rebuild` 以非零码退出（实测 2026-12-09）。
        #
        # 有界重试：判据是「最终状态」，不是「启动瞬间」。真违规时耗尽次数照样
        # 变红，所以没有放宽断言，只是不再把时序噪声当成故障。
        Restart = "on-failure";
        RestartSec = 2;
      };
      startLimitBurst = 5;
      startLimitIntervalSec = 60;
      script = clientCheck.script;
    };
  };
}
