# 代理不变量（net-policy）

「不管用哪个代理客户端（miho / sib / dae）都必须成立」的那些规则。事实源在
`modules/nixos/net-policy`：那里只声明**要什么**，每个客户端模块自己渲染成
自己的语法。

## 为什么要有这个文件

本机三种客户端 schema 完全不同，而这些规则过去在每家的配置里各写一份，
其中两份在 age 密文里（不可 review、无 diff、CI 看不见）。结果是**已经漂了**：
2026-10-26 实测 zen14 上 sib 的 `route_exclude_address` 有 9 条、miho 只有 7 条，
NTP 直连规则只有 miho 有。靠纪律对齐三份配置不现实，只能靠单一事实源。

## 清单

| 不变量 | 值 | 为什么 |
|---|---|---|
| 校时端口直连 | `bypassProxyPorts = [ 123 ]` | NTP 走代理 → 时钟准不准取决于代理节点。2026-10-26 nova13 因此偏 45 分钟（开机 27 小时零次成功 step），还差点把当天的事故复盘带偏 |
| 集群/overlay 网段不进代理 | `bypassProxyCidrs`（ET overlay、两套 VPC 子网、cilium overlay、老集群 CIDR） | 这些包被 TUN 劫持后症状离真因极远：ET 把自己的虚拟地址当 P2P 候选广播 → 自指链路 → 100% 丢包；cilium vxlan 端点进代理 → 跨节点 pod 全断 → 解析不了 kube-dns → build pod `ImagePullBackOff` |
| tcp-forward 的 loopback 不进代理 | `bypassProxyLoopback = [ 127.0.0.2/32 127.0.0.3/32 ]` | 不排除 → 本机连不上自己的转发端口（test-mysql / prod-mysql） |
| 代理入口域名走真实解析 | `dnsDirectDomainTokens`（token，值在密文） | 见「代理入口的两条闸门」 |
| 代理服务器地址不进 TUN | `tunnelExcludeTokens`（token，值在密文） | 同上 |
| tun 的 DNS 归创建者 | `resolved-dns-no-plaintext` 跳过带 `~.` 路由域的接口 | 代理 tun 接管了全部解析，它的 DNS 必须由它自己提供。被外部改成公网 DNS → 查询不进代理 → fakeip 失效 → 域名答真实 IP → 命中「非内网 → 直连」→ 超时。2026-10-27 实测 |
| 代理在跑就必须拥有系统 DNS | `net-policy-check` 断言：存在带 `~.` 的作用域，且其 DNS 是回环/私网 | 没有 `~.` 时 resolved 走物理网卡的 DoT 上游：fakeip 用不上、域名规则只能靠嗅探兜、查询内容对国内递归可见。sib 由 `tun.dns_mode=native/hijack` 建立，miho 由 `mihomo-dns-owner.service` 补写 |

具体值见 `modules/nixos/net-policy/default.nix`（不在文档里重复，避免第二份真相）。

## 各客户端的渲染状态

| 客户端 | `rules` 前置 | 地址排除 | 备注 |
|---|---|---|---|
| miho (mihomo) | ✓ `rules` + `DST-PORT,<p>,DIRECT` | ✓ `tun.route-exclude-address`（与 extraConfig 取并集） | 见 `modules/nixos/miho` |
| sib (sing-box) | ✓ `route.rules` 前插 `{port=[…], outbound="直连"}` | ✓ `inbounds[tun].route_exclude_address`（与密文取并集 + `unique`） | 见 `modules/nixos/sib` 的 prepare 脚本 |
| dae (eBPF) | ✗ | ✗ | **未接入**，启用时会打 `warnings`。前置条件见 `docs/dae-cilium-tcx.md`（dae 与 cilium 的 tcx 冲突） |

## 验证

```bash
# 生成期：三个客户端各自的配置自检（sib 用 sing-box check；miho 用 mihomo -t）
systemctl status net-policy-check     # 运行时核对：生效的配置里确实有这些条目
journalctl -u net-policy-check -n 20

# 手工抽查（结果导向，比断言文本更硬）
ip route get 8.8.8.8                  # 出现 dev Meta / singtun 说明在走代理
timedatectl timesync-status           # Delay 应为几十毫秒、server 为境内
```

`net-policy-check` 抓的是「合并脚本静默失效」——例如 jq/yq 程序写错导致
合并变成 no-op、或上游配置换了字段名。它核对的是**跑起来的配置文件**，不是 nix 表达式。

## 变更流程

1. 改 `modules/nixos/net-policy`（唯一的改动点）。
2. `nixos-rebuild switch`。两个客户端的 `restartTriggers` 都带了 policy 产物，
   不写这条会出现「改了 nix 但行为没变」。
3. `systemctl start net-policy-check` 确认通过。
4. ⚠️ **不要再往 age 密文里加同样的条目** —— 那正是漂移的来源。密文只放
   节点、凭据、域名/geoip 规则这类「会变且不需要 review」的东西。

## 代理入口的两条闸门

代理客户端自己也要用域名连出口服务器。这件事和「目标网站怎么解析」是两条独立的
链路，混在一起会出一个很难查的故障：

1. 客户端查出口服务器的域名，而上游 DNS 就是本机代理（fakeip 模式）→ 拿到假地址
2. 客户端连假地址 → 被 TUN 抓回来、反查成域名 → 按 `final` 走代理
3. 于是「客户端到服务器」的握手被塞进了另一条代理链路，永远超时

实测症状：客户端每 500ms 重连一次、节点永久不可用，而 `sing-box check` 和服务
健康检查全部通过。

两条闸门必须同时关，只关一条都不够：

| 闸门 | 声明 | 作用 |
|---|---|---|
| 入口域名真实解析 | `dnsDirectDomainTokens` | 这些域名走真实上游，不被 fakeip 改写；同时写进直连解析策略 |
| 服务器地址不进 TUN | `tunnelExcludeTokens` | 目标地址在 nfqueue 阶段就被放行 |

- 只关第一条：客户端拿到真实地址后，目标变成 IP 字面量，域名规则匹配不到，
  包照样进 TUN 绕一圈（表现为「首次能连上、握手偶发超时」）
- 只关第二条：应用侧拿到的仍是假地址，语义上还是代理流量，还多绕一层 fakeip 反查

两者都只声明 token，真值在密文里，prepare 阶段展开——公开仓库不能出现这些地址。

### 验收陷阱：别用 nft set 判断

`nft list set inet sing-box inet4_route_exclude_address_set` 的内容对应的是
`route_exclude_address_set`（rule_set 引用），**不是** `route_exclude_address`。
后者加了新地址后，set 里看不到它们，但包在 nfqueue 处理时已被放行、不产生
inbound 日志。

正确验收：看客户端日志里还出不出现这些目标的 `inbound connection`。

## 真实地址的归属：排除表与解析策略是一对

fakeip 只把「查询」本地化了，没有把「真实地址」本地化。一个域名一旦被排除在
fakeip 之外（`fake-ip-filter`），客户端就必须真的去问上游 —— 而默认上游
`nameserver` 是经代理的。于是「要真实地址」这件事反过来绑到了节点上：节点全挂，
这类域名就解析不出来。

必须拿到真实地址的只有三类，`dnsRealAddressGeosites` 与 `dnsDirectDomainTokens`
覆盖它们：

| 类别 | mihomo（`geosite:` 后的名字） | sing-box（rule_set 标签） |
|---|---|---|
| 内网域名 | `private` | `geosite-private` |
| 校时域名 | `category-ntp` | `geosite-ntp` |

多数类目恰好是「sing-box 侧 = `geosite-` + mihomo 名」，但 `category-ntp` 是例外：
它在 sing-box 侧叫 `geosite-ntp`。按前缀机械拼接，sib 侧会去检查一个不存在的标签，
而这类断言「通过」得毫无意义 —— 它验证的是「一个不存在的名字不在不存在的规则里」。
所以映射写成显式声明（`dnsRealAddressGeosites` 是 attrset，键是 mihomo 名、
值是 sing-box 标签），不做字符串拼接。

为什么必须真实地址：

| 类别 | 后果 |
|---|---|
| 内网域名 | 192.168 之类被改写成 198.18.x 之后直连失效 |
| 校时域名 | 解析失败 → 时钟漂移 → TLS 证书校验报错，报错点离原因很远 |
| 代理入口域名（`dnsDirectDomainTokens`） | 见上一节：鸡生蛋 |

两种方言的落点：

| 客户端 | 排除假地址 | 指定真实地址的解析者 |
|---|---|---|
| miho | `dns.fake-ip-filter` | `dns.nameserver-policy` → `dns.direct-nameserver[0]` |
| sib | fakeip server 的 `filter` | `dns.rules` 里 `rule_set → dns-direct` |

`mihomo-render` 把两者绑在一次展开里，**并覆盖密文的同名条目**：这几个域名的
解析上游由 net-policy 决定；密文里换一种同名 DoH 的写法，只会让「是否真的直连」
变成两次人工核对。直连上游直接取 base 已有的 `direct-nameserver`，不另立第二份
地址 —— 那条上游本来就是「直连出站解析真实 IP」用的，语义一致。

`net-policy-check` 对两种方言都断言这一对同时存在。只断言其中一个，等于只检查了
「要真实地址」，没检查「谁给」—— 这正是这条不变量过去漂掉的方式。

实测（2026-12-03）：zen14 的 `ntp.aliyun.com` 真实解析走 `1.1.1.1:443`，出站链
经过节点；同一天 nova13 的 sib 密文里有 `geosite-private/ntp → dns-direct`。
同一个不变量，一台机器有一台没有 —— 这就是把它搬进 net-policy 的原因。

## 地址族与协议：候选集，不是动态切换

代理客户端**不会**在连接失败后换地址族或换协议：

- `domain_resolver.strategy` / `ip-version` 只是「优先解析哪一族」，不是失败转移
- 实测：屏蔽某节点的 v4 后 45 秒，QUIC 出站的尝试目标始终是 v4，0 次尝试 v6
- QUIC/UDP 也没有 TCP 那种 Happy Eyeballs（那是 TCP 的连接竞速机制）

想要「v4 挂了走 v6」「UDP 慢了换 TCP」，正确做法是**把不同组合拆成独立出站，
全部塞进 urltest 候选**，让实测延迟决定：

| 出站 | 协议 × 地址族 | 怎么来 |
|---|---|---|
| `节点` | QUIC × v4 | 常规节点定义 |
| `节点-v6` | QUIC × v6 | 节点加可选 `server6` 字段，转换器派生 |
| `节点-tcp-v6` | TCP × v6 | `vless-reality` 类型的独立节点 |

注意 urltest 选的是**最快节点**，不是「同节点的另一条地址族」——v4 节点挂掉时，
只要别的 v4 节点还活着且更快，就不会用到同节点的 v6。要「宁可慢也留在同一台」
得用 `fallback` 出站，语义不同。

## v6 腿的自动剔除（`proxy-v6` 模块）

v6 腿在只有 v4 的网络里是一条永远失败的候选，而「有没有 v6」取决于当前网络。
构建期决定不了，所以改成运行时判断：

1. 客户端 prepare 阶段把节点清单里的 v6 字面量写进 `/run/proxy-v6/targets`，
   再调用 `proxyV6.checkScript`：stdout `1` = 有可用 v6。
2. 判据是「能不能真的用」：非 ULA 全局地址 + 默认路由，且能 ICMPv6 到任一节点
   v6 服务器（全部失败时退到公共 v6 目标的 TCP 443）。只看地址会在路由黑洞时
   误判成有 v6。
3. 结果 `0` 时，两个客户端各自剔除 tag 以 `-v6` 结尾的节点：
   - sib：jq 删出站 + 每个分组成员；组被删空退回「直连」
   - miho：`mihomo-render --drop-suffix '-v6'`；组被删空退回 `DIRECT`
4. `proxy-v6-watch.timer` 每分钟重测；连续两次结果翻转才重启客户端 unit
   （`clientService` 自动取 sib / miho 中启用的那个），避免丢一个 ICMP 包就
   掐断全部连接。

命名约定是这套机制的前提：**v6 腿的 tag 一律以 `-v6` 结尾**，派生腿
（`server6`）和显式 socks 腿（如 tuic 的 v6 上游）都遵守。

### 有 v6 时剔除同节点的 v4 腿

同一个节点的 v4 腿不是「备用」：它和 v6 腿在同一个 urltest 组里竞争，谁快用谁。
2026-12-09 18:03:58 实测了代价：本机到美国节点的 v4 路径失联约 4 分钟，同一台
服务器的 v6 腿全程正常，而「美国」组在这 4 分钟里仍把每次拨号交给 v4 腿
（服务端同一时段零 accept），17 秒的重试预算用尽 → 一次 turn error。

所以 v6 可用时，prepare 阶段额外剔除**本机 provider 提供的 v4 socks 上游**
（`mihomo-render --drop-name`），只留它的 v6 孪生腿：

- 剔除按精确名，且必须命中：节点改名/退役会让这条规则静默变成 no-op，而症状
  恰好就是「默认出口悄悄退回坏腿」。没命中时渲染器直接报错退出。
- v6 不可用时走上面的 `-v6` 剔除分支，v4 腿自动回到候选里；两条规则互斥。
- 剔除名单从运行时节点清单派生：`kind=socks`、带 `relay` 描述、以 `-v6`
  结尾、且同名 v4 节点存在 —— 也就是「本机 relay 客户端那条固定走 v4 的腿」。
  xray 的 socks 上游按域名自己解析（实测 v4/v6 都在用），其它节点的 v4/v6
  也是同一域名的两种解析，都交给 urltest 竞争即可。

## url-test 的健康检查不做懒加载

`url-test` 组默认 `lazy: true`：只有组在最近一个 `interval` 内被实际调用过，
那一轮健康检查才会跑，否则整轮跳过（mihomo `adapter/provider/healthcheck.go`
的 `process()`）。而选点只看健康检查写下的 `alive` 与 `delay` —— **拨号失败
本身不会把节点标死**。

第二个默认值把窗口进一步拉长：失败计数要求 `max-failed-times`（默认 5）次失败
落在 `timeout`（默认 5s）内，才会强制体检（`adapter/outboundgroup/groupbase.go`
的 `onDialFailed()`）。客户端一旦用指数退避，失败被摊到十几秒，计数在 5 秒处
清零，永远凑不满。

2026-12-09 18:03–18:07 的实测（该组只服务 relay 一个域名）：

| 时刻 | 事件 |
|---|---|
| 18:03:05 | 最后一次走该组的请求（最后一次 touch） |
| 18:03:26 | 体检跑（距 touch 21s）→ 节点仍 alive，delay ≈ 180ms |
| 18:03:58 | v4 链路失联 |
| 18:04:26 / 18:05:26 / 18:06:26 | 距 touch 81 / 141 / 201s → **三轮全部跳过** |
| 18:06:45–18:07:02 | 6 次拨号全部打到死节点；失败计数最大到 4（第 5 次时已超 5s 窗口） |
| 18:07:26 | touch 恢复后的第一次体检 → 节点这才被标死，比失败晚 24 秒 |

所以渲染时给所有 `type: url-test` 的组写 `lazy: false` 与
`max-failed-times: 2`（`mihomo-render --url-test-eager`）：

- 体检按 `interval` 无条件跑：空闲组里的死节点最多 `interval + timeout` 后被摘掉；
- 连续 2 次拨号失败（落在默认 `timeout` 窗口内）就强制一轮体检，退避再长也够；
- `select` 不体检；`fallback` / `load-balance` 的选点语义不同，不动；
- 代价是每组每 `interval` 探一遍自己的节点（美国组 8 条 ≈ 8 次/分钟的 204 请求）。

## fakeip 的 IPv6 闸门

`fakeipInet6Range` 默认 `null`（关闭），此时 AAAA 查询返回空，应用侧拿不到任何
v6 地址。设成 CIDR 才打开。三个前提：

1. **本机不需要公网 IPv6** —— fakeip 是本地生成的地址，出口在节点那边
2. **段不能用 ULA**（`fc00::/7`）：本模块有 `ip_is_private → 直连` 规则，ULA 会被
   判成内网地址，fakeip 目标可能被误判成直连。用非私有段
3. 打开后 fakeip 的 v6 与 v4 并存，应用会同时拿到两者

打开后**真实连接仍然优先 v4**：`dns.strategy: prefer_ipv4` + direct 出站
`domain_strategy: null` 让「有 A 记录就用 A」。所以 v6 只在两种情况下生效：
目标只有 AAAA，或走的是显式配了 v6 server 的出站。

反面结论：**不要为了提速把全局改成 `prefer_ipv6`** —— 国内 v6 的路由质量普遍
不如 v4，会把国内流量推到差路径上。

## 谁拥有接口的 DNS

resolved 把两个资源分给了两层，两层不能互相覆盖：

| 接口 | DNS 所有者 | 值 | 失守后 |
|---|---|---|---|
| 物理网卡（wlp1s0） | `resolved-dns-no-plaintext` | 阿里 DoT（`223.5.5.5#dns.alidns.com`） | 代理停机时回落 DHCP DNS，明文泄露 |
| 代理 tun（singtun0 / Meta） | 代理自己 | sib：sing-box 推导 `172.19.0.2` + `~.`；miho：`127.0.0.1` + `~.`（`mihomo-dns-owner` 写入） | fakeip 失效，本该走代理的流量变直连超时 |

**为什么不能合并成一套**：两者的语义相反。物理网卡的 DNS 是「没人管的时候用我」，
所以必须是加密的公共上游；代理 tun 的 DNS 是「所有查询都问我」，所以必须指向代理
自己。把后者改成前者，就等于把 fakeip 摘掉而保留了 TUN 路由——最难查的一种组合：
解析成功、连接建立、但方向错了。

**为什么不用改全局上游来实现**：`FallbackDNS` 只在「没有任何其它上游信息」时生效
（`man 5 resolved.conf`），它**不是故障转移**。把 `DNS=` 全局改成 `127.0.0.1`，代理
一停就变成「没有 DNS」，而不是「回落阿里 DoT」。要拿到条件切换，只能用链路作用域：
`~.` 在 → 代理拥有全部解析；tun 消失 → 作用域消失 → 落回物理网卡。

**谁负责写 `~.`**：

| 客户端 | 机制 |
|---|---|
| sib | sing-box 的 `tun.dns_mode`。1.13.2 起就会写（issue #3878，当时是隐式行为），1.14 才变成正式开关：`hijack`（默认）= `native` + 劫持 53 |
| miho | mihomo 没有对应能力，由 `mihomo-dns-owner.service` 在 tun 就绪、DNS 监听就绪后写 per-link DNS + `~.` |

两者都不写全局上游。自检**不认谁来写，只认结果里有没有**：没有任何接口带 `~.`
就是失败（2026-12-03 补的断言；此前 zen14 一直是这个状态却检查通过）。

**失效方向是刻意选的**：`mihomo-dns-owner` 在 DNS 监听没就绪时**不设** DNS 并
失败退出，宁可留在旧上游（能解析，但查询不进代理），也不把解析指到一个没人应答
的地址上（所有查询失败）。

**判据有两条，主次不能反**：

1. 带 `~.` 路由域 → 跳过。这是语义判据，而且覆盖了真实运行时路径：Wi-Fi 重连、
   NetworkManager 重启都会再触发 up，那时 tun 早已带上 `~.`。
2. `/sys/class/net/<if>/device` 不存在 → 跳过。这是结构兜底，只补一个窗口：
   客户端创建 tun 后先无 `~.`、随后才设（sing-box 自己写，miho 由 dns-owner 写），
   dispatcher 可能赶在中间。

只留第二条也能工作，但它解释不了「为什么」，下次有人改判据时很容易改错。

**验结果，不只看脚本**：`net-policy-check` 里有两条运行时断言——(1) 必须存在带 `~.`
的接口；(2) 那个接口的 DNS 必须是私网/回环。任一条违反该单元就 failed。这是唯一
能接住「判据写对了但被别的东西覆盖」的手段：

```bash
resolvectl status Meta              # miho：DNS Servers 应是 127.0.0.1，且 DNS Domain 有 ~.
resolvectl status singtun0          # sib ：DNS Servers 应是 172.19.0.2 / fdfe:…，不是公网
resolvectl query www.gstatic.com    # 应返回 fakeip（198.18.x.x），不是真实 IP
systemctl status mihomo-dns-owner    # miho：failed 说明 tun/DNS 监听没就绪，此时查询仍走旧上游
systemctl status net-policy-check   # 失败时会直接标出缺作用域、或哪个接口的 DNS 跑偏了
```

## 待办

- `sib-conf` 密文里仍留着 `route_exclude_address` 副本（与 net-policy 重叠）。
  现在靠 `unique` 去重所以无害，但应下掉，只留一处。
- dae 渲染器。前置条件：cilium 的 `bpf.enableTCX=false` 或换方案，见
  `docs/dae-cilium-tcx.md`。在那之前 dae 属于「用不了还养着一套配置」。
