# 代理节点清单的方言转换器（单一事实源：nix-secrets 的 proxy-nodes.json.age）。
#
# 输入：{ "nodes": [ ... ] }，每个节点是中性定义：
#   hysteria2: { kind, name, server, server6?, port, hopPorts{start,end}, password, sni, sibGroups? }
#   vless-reality: { kind, name, server, port, uuid, publicKey, shortId?, sni, sibGroups? }
#   socks    : { kind, name, port }          —— 本机 provider 提供的 socks5 上游
#   vless-xhttp: { kind, name, server, port, uuid, sni, alpn?, fingerprint?, xhttpOpts, sibGroups? }
#              —— mihomo 原生 xhttp；sing-box 不支持该传输，sib 侧会跳过
#
# 输出：{ sib: [...outbounds], sibGroups: { 组名: [节点名] }, miho: [...proxies] }
# 三家方言差异只在这里收敛：
#   · sib  : server_ports 是 "8900:8990" 区间字符串，socks 用 type=socks
#   · miho : ports 是 "8901-8990"，socks 用 type=socks5
#
# 为什么在运行时跑而不是 nix 求值：节点清单是敏感的（server/密码/SNI），
# 经 nix 求值就会变成世界可读的 /nix/store 文件。这里只让「转换逻辑」进 store。

# 带 server6 的节点额外派生一个 v6 出站：同一节点、同一份凭据，只是 server 换成
# v6 字面量；名字加 -v6 后缀，sibGroups 原样继承（所以会自动进「自动选择」等组）。
#
# 为什么不用「域名 + domain_resolver.strategy=prefer_ipv6」派生：那只是换解析偏好，
# 出站仍然只有一条链路——v4 挂了也走 v6，反过来 v6 挂了也回不来。两个独立出站 +
# urltest，才能让「哪族活着就用哪族」由测速决定。
# 实测依据（2026-10-27）：屏蔽某节点的 v4 后 45 秒，QUIC 出站 0 次尝试 v6——
# 它不会替你换族（QUIC/UDP 也没有 TCP 那种 Happy Eyeballs）。
def expand_v6:
  if (.server6 // null) == null then [ . ]
  else [ ., (. + { name: (.name + "-v6"), server: .server6 }) ]
  end;

# 直连地址派生：节点的 server（域名或 IP 字面量）必须进 net-policy 的直连表，
# 否则代理请求会指回自己（自指回环）。
#
# 原先这张表是手写的（net-policy-addresses.json 的 directCidrs/directDomains）：
# 漏一条 = 该节点的流量绕一圈；退役一个节点又会在表里留一条永远走不到的项，
# 而 check-nodes.sh 只校验「节点地址必须在表里」，查不出多出来的项。
# 这里从最终有效的节点集合派生，调用方把 .addresses 与密文表取并集即可。
def ip_literal: test("^[0-9.]+$|:");
def loopback: test("^127\\.[0-9.]+$|^::1$|^localhost$");
def cidr: if test(":") then . + "/128" else . + "/32" end;

def require($f):
  if has($f) and .[$f] != null then .
  else error("proxy-nodes: 节点 \(.name // "?") 缺少字段 \($f)")
  end;

# 节点对外拨号用到的地址：主入口 server，加上 xhttp 上下行分离时下行连接的
# server/address。后者如果不进直连表，fake-ip-filter / directDomains 就会漏掉
# 下行域名，只能靠密文地址表手工补。
def node_servers:
  (.xhttpOpts // {}) as $x
  | [
      (.server // empty),
      (($x["download-settings"] // {}) | .server // empty),
      (($x.downloadSettings // {}) | .address // empty),
      ((($x.extra // {}) | .downloadSettings // {}) | .address // empty)
    ]
  | map(select(type == "string" and length > 0));

# mihomo v1.19.34 adapter/outbound/vless.go 的 XHTTPOptions / XHTTPReuseSettings /
# XHTTPDownloadSettings 的 proxy tag。mihomo 的 structure 解码器对未知字段是
# 静默忽略，所以这里必须显式白名单：字段名写成 Xray 的 camelCase（xmux /
# downloadSettings / maxConcurrency）不会报错，只会让选项静默失效。
def mihomo_xhttp_keys:
  [ "path", "host", "mode", "headers", "no-grpc-header",
    "x-padding-bytes", "x-padding-obfs-mode", "x-padding-key",
    "x-padding-header", "x-padding-placement", "x-padding-method",
    "uplink-http-method", "session-placement", "session-key",
    "session-table", "session-length", "seq-placement", "seq-key",
    "uplink-data-placement", "uplink-data-key", "uplink-chunk-size",
    "sc-max-each-post-bytes", "sc-min-posts-interval-ms",
    "reuse-settings", "download-settings" ];

def mihomo_reuse_keys:
  [ "max-concurrency", "max-connections", "c-max-reuse-times",
    "h-max-request-times", "h-max-reusable-secs", "h-keep-alive-period" ];

def mihomo_download_keys:
  [ "path", "host", "headers", "reuse-settings",
    "server", "port", "tls", "alpn", "ech-opts", "shadow-tls-opts",
    "restls-opts", "jls-opts", "reality-opts", "skip-cert-verify",
    "name-cert-verify", "fingerprint", "certificate", "private-key",
    "servername", "client-fingerprint" ];

def reject_unknown_keys($name; $field; $allowed):
  if type != "object" then
    error("proxy-nodes: \($name) 的 \($field) 不是对象")
  else
    (keys_unsorted - $allowed) as $bad
    | if ($bad | length) > 0 then
        error("proxy-nodes: \($name) 的 \($field) 含 mihomo 1.19.34 不认识的字段 \($bad | join(", "))（是否是 Xray 方言的 camelCase/extra？mihomo 会静默忽略）")
      else
        .
      end
  end;

def sib_outbound:
  if .kind == "hysteria2" then
    require("server") | require("hopPorts") | require("password") | require("sni")
    | {
        type: "hysteria2",
        tag: .name,
        server: .server,
        server_ports: ["\(.hopPorts.start):\(.hopPorts.end)"],
        password: .password,
        tls: { enabled: true, server_name: .sni }
      }
  elif .kind == "socks" then
    require("port")
    | { type: "socks", tag: .name, server: "127.0.0.1", server_port: .port }
  elif .kind == "vless-reality" then
    # flow 必须与服务端一致：服务端没配就不要写，配了就必须带，否则握手失败。
    require("port") | require("uuid") | require("publicKey") | require("sni")
    | {
        type: "vless",
        tag: .name,
        server: .server,
        server_port: .port,
        uuid: .uuid,
        flow: (.flow // null),
        tls: {
          enabled: true,
          server_name: .sni,
          utls: { enabled: true, fingerprint: "chrome" },
          reality: {
            enabled: true,
            public_key: .publicKey,
            short_id: (.shortId // "")
          }
        }
      }
    | with_entries(select(.value != null))
  elif .kind == "vless-xhttp" then
    # sing-box 的 V2Ray transport 只有 http/ws/quic/grpc/httpupgrade，没有 xhttp。
    # 这类节点在 sib 上继续走清单里那条 socks（本机 xray-client），这里跳过。
    empty
  else
    error("proxy-nodes: 未知 kind \(.kind)（节点 \(.name // "?")）")
  end;

def miho_proxy:
  if .kind == "hysteria2" then
    require("server") | require("port") | require("hopPorts") | require("password")
    | {
        name: .name,
        type: "hysteria2",
        server: .server,
        port: .port,
        ports: "\(.hopPorts.start)-\(.hopPorts.end)",
        password: .password
      }
      + (if .sni != null then { sni: .sni } else {} end)
  elif .kind == "socks" then
    require("port")
    # udp 必须显式写 true。mihomo 的 Socks5Option.UDP 默认 false，而
    # `match()` 对 `NetWork == UDP && !adapter.SupportUDP()` 的处理是
    # `continue` —— 跳过这一条规则继续找下一条，最后一张牌也跳过时
    # 落到 `return proxies["DIRECT"], nil, nil`，日志只留一行
    # `[UDP] ... doesn't match any rule using DIRECT`。
    # 后果不是「UDP 报错」，而是「UDP 静默绕过全部分流规则直连」：当前主链路
    # 是 socks5 中继时，浏览器的 HTTP/3 一条都不经代理（2026-12-08 实测）。
    #
    # 已验证本机三个 socks 上游都能吃 UDP ASSOCIATE：tuic-client（12194）、
    # xray-client xhttp（1086）、xray-client v6 腿（1088），1500 字节双向通透。
    # 只对 mihomo 方言需要这一行；sib 的 socks 出站默认就支持 UDP。
    | { name: .name, type: "socks5", server: "127.0.0.1", port: .port, udp: true }
  elif .kind == "vless-reality" then
    require("port") | require("uuid") | require("publicKey") | require("sni")
    | {
        name: .name,
        type: "vless",
        server: .server,
        port: .port,
        uuid: .uuid,
        network: "tcp",
        tls: true,
        servername: .sni,
        udp: true,
        flow: (.flow // null),
        "client-fingerprint": "chrome",
        "reality-opts": ({
          "public-key": .publicKey,
          "short-id": (.shortId // ""),
          # 新版 Xray 服务端要求客户端带 ML-KEM key share，只发纯 X25519 时
          # 服务端解不开 sessionId（日志 processed invalid connection）。
          # 旧服务端如果不认，就不要给那条节点设 mlkem。
          "support-x25519mlkem768": (if .mlkem then true else null end)
        } | with_entries(select(.value != null)))
      }
    | with_entries(select(.value != null))
  elif .kind == "vless-xhttp" then
    require("port") | require("uuid") | require("xhttpOpts")
    | . as $node
    | .name as $n
    | .xhttpOpts as $x
    | ($x | reject_unknown_keys($n; "xhttpOpts"; mihomo_xhttp_keys)) as $_checked_top
    | if ($x.mode // "") != "stream-up" then
        error("proxy-nodes: \($n) 的 xhttpOpts.mode 必须是 \"stream-up\"（服务端锁定 stream-up；mihomo 缺省/auto 会落到 packet-up，被 nginx grpc_pass 拒绝）")
      else
        $node
      end
    | if ($x["reuse-settings"]? != null) then
        (($x["reuse-settings"] | reject_unknown_keys($n; "xhttpOpts.reuse-settings"; mihomo_reuse_keys)) as $_checked_reuse | $node)
      else
        $node
      end
    | if ($x["download-settings"]? != null) then
        (($x["download-settings"] as $d
          | ($d | reject_unknown_keys($n; "xhttpOpts.download-settings"; mihomo_download_keys)) as $_checked_download
          | if ($d["reuse-settings"]? != null) then
              (($d["reuse-settings"] | reject_unknown_keys($n; "xhttpOpts.download-settings.reuse-settings"; mihomo_reuse_keys)) as $_checked_download_reuse | $node)
            else
              $node
            end) as $_checked_download_all | $node)
      else
        $node
      end
    | {
        name: .name,
        type: "vless",
        server: .server,
        port: .port,
        uuid: .uuid,
        network: "xhttp",
        tls: true,
        udp: true,
        servername: .sni,
        alpn: .alpn,
        "client-fingerprint": (.fingerprint // "chrome"),
        "xhttp-opts": .xhttpOpts
      }
    | with_entries(select(.value != null))
  else
    error("proxy-nodes: 未知 kind \(.kind)（节点 \(.name // "?")）")
  end;

.nodes as $raw
# add 在空清单上返回 null（不是 []）：节点清单被清空时不要让下游用 [] 迭代
# 一个 null，报出来的错会指向「Cannot iterate over null」，与真实原因无关。
| ($raw | map(expand_v6) | add // []) as $nodes
| ($nodes | map(sib_outbound)) as $sib
| ($sib | map(.tag)) as $sibTags
| {
    sib: $sib,
    # 组名 → 成员列表。按节点顺序追加，不排序：selector 的默认项是列表第一项。
    #
    # 成员只取「真的产出了 sib 出站」的节点。有的 kind 在 sib 没有对应传输
    # （vless-xhttp），sib_outbound 对它是 empty；这时若还把名字写进组，
    # sib-prepare 末尾的引用检查会以「组 X → 不存在的出站 Y」失败，服务起不来。
    #
    # 判据直接取 $sib 的 tag 列表，不在这里重述「哪些 kind 能进 sib」—— 那会成为
    # 第二份事实源，下次新增 kind 时又要同步一次，而漏掉同步的后果就是上面那条。
    sibGroups: (
      reduce ($nodes[] | select(.name as $n | $sibTags | index($n))) as $n ({};
        reduce ($n.sibGroups // [])[] as $g (.;
          .[$g] = ((.[$g] // []) + [$n.name])
        )
      )
    ),
    miho: ($nodes | map(miho_proxy)),
    # 节点地址并入密文地址表（并集、去重、保持幂等）。socks 节点没有 server
    # 字段（本机 127.0.0.1），自然不会进表。
    addresses: (
      ($addr[0] // {}) as $a
      | ($nodes | map(node_servers) | add // []) as $servers
      | $a
      | .directCidrs = (((($a.directCidrs) // []) + [ $servers[] | select(loopback | not) | select(ip_literal) | cidr ]) | unique)
      | .directDomains = (((($a.directDomains) // []) + [ $servers[] | select(loopback | not) | select(ip_literal | not) ]) | unique)
    )
  }
