{
  writeShellApplication,
  sing-box ? null,
  mihomo ? null,
  jq,
  curl,
  yq-go,
  coreutils,
  util-linux,
  gawk,
}:

# 代理节点质量探针：按「真实可用性」而不是 RTT 选节点。
#
# 为什么不能用客户端自带健康检查：url-test / urltest 只发一个 204，跑在**已建立**
# 的会话上，测到的是 200–300ms 的热会话；而首次连接要付握手代价。本脚本每个候选
# 都用一个全新的临时实例 + 换一次 selector，等于强制走一次冷启动。
#
# 2026-10-28 修正一条早期结论：一度测出域名节点「冷启动 5.9s」，抓包发现进程
# 启动到首个 UDP 包之间有 5 秒空档 —— 那段时间花在 DNS 上，而本机 DNS 走 TUN
# （fakeip），查询被绕回运行中的客户端。在探测配置里显式指定直连解析器后，
# 同一节点从 5.9s 降到 0.7–0.9s。也就是说「冷启动慢」有八成是探测自己造成的。
# 现在每个候选的探测配置都带 dns.servers + route.default_domain_resolver。
#
# 输入只有两样：运行中的客户端配置（含 Clash API 地址/密钥，root 可读）和组名。
# 候选节点从 API 现读，不写死在 nix 里 —— 节点名、协议、地区都不进公开仓库。
#
# 支持两种客户端方言（按配置文件自动识别）：
#   · sib    —— sing-box，JSON，API 在 experimental.clash_api；
#   · mihomo —— mihomo，YAML，API 在顶层 external-controller / secret。
#
# 两者的「Clash API」是同一套协议，探测路径也走同一条：起**一个**临时实例，把该
# 组的全部候选装进去，用 selector 逐个切过去再打一发。方言只决定临时配置怎么写
# （mihomo: mixed-port + external-controller；sib: mixed 入站 + clash_api）。
#
# 为什么不是「每个候选起一个进程」（sib 早期就是这么做的，2026-12-09 改掉）：
# 那样任何失败 —— 进程起不来、配置不兼容、超时、抢不到 CPU —— 都只有 exit code 1
# 一个语义，与「节点死了」无法区分。而 fails 是选节点的**硬门槛**，于是一次探测
# 侧的故障会被记成整组候选全部死亡，脚本停在原地不再切换，日志里只有一句
# 「所有候选都失败」。常驻实例把三种情况分开了：
#   · 实例起不来   → 探测自身坏了（跳过整组，不写 fails）；
#   · 切不到这个候选 → 该候选不可测（跳过，不写 fails）；
#   · 切过去后请求失败 → 节点真的不通（写 fails）。
#
# 探测 URL 决定测的是什么：204 量的是冷启动握手，几百 KB 的文件才量吞吐。
# 后者是这条线的分水岭 —— 实测（已退役的）日本节点 204 延迟更低（190ms vs 290ms），
# 吞吐却只有香港的 1/6（51KB/s vs 180–330KB/s）。
#
# 两类样本分开记账（2026-11-10 修正）：
#   · 全量轮（--url，几十秒到十分钟一次）——更新排序用的 EWMA；
#   · 快速轮（--quick-url，60s 一次）——只更新可用性信号（fails/ok/last_seen）。
#   混在一起写 EWMA 会让 204 样本以 10–30 倍的频率覆盖吞吐评分，现任节点被系统性
#   高估，25% 门槛对其它候选永远不可达。
#
# 输出：写 state.json（EWMA + 连续失败数 + last_seen），并（非 dry-run 时）通过
# API 切换 selector。带迟滞：新节点要显著更好且过了最小驻留时间才切，否则链路
# 抖动会让分组跟着噪声横跳。评分条目不在候选里后还留 --ttl 秒（默认 24h）：
# v6 掉线时 -v6 节点会整组消失，回来时不该从零重算。
writeShellApplication {
  name = "proxy-quality";

  runtimeInputs = [
    jq
    curl
    yq-go
    coreutils
    util-linux
    gawk
  ]
  ++ (if sing-box != null then [ sing-box ] else [ ])
  ++ (if mihomo != null then [ mihomo ] else [ ]);

  text = ''
    config=""
    group=""
    group_file=/var/lib/proxy-quality/group
    url="https://www.gstatic.com/generate_204"
    bytes=65536
    timeout_s=8
    state=/var/lib/proxy-quality/state.json
    api_wait=60
    dns_server=223.5.5.5
    samples=2
    min_dwell=1200
    improvement=0.25
    # α 留空表示「按 --interval / --tau 现算」；显式给 --alpha 则原样使用。
    alpha=""
    interval_s=0
    tau_s=3000
    # 不在候选里、但最近测过的评分保留多久（秒）。给 -v6 这类会整组消失的节点
    # 留历史：v6 掉线时它们被剔出配置，回来时不该从零重算。
    ttl=86400
    dry_run=0
    quick=0
    quick_fails=2
    client=auto
    quick_url="https://www.gstatic.com/generate_204"
    excludes=()

    usage() {
      cat <<'EOF'
    proxy-quality - 按实测可用性选择代理节点

    用法:
      proxy-quality --config <运行中的客户端配置> --group <selector 组名> [选项]

    选项:
      --group-file <路径>     从文件读组名（默认 /var/lib/proxy-quality/group）。
                              每行一个，全部处理；优先于 --group。
      --client <auto|sib|mihomo>
                              客户端方言（默认 auto，按配置内容识别）。
      --url <探测 URL>        默认 https://www.gstatic.com/generate_204
      --quick-url <URL>       存活检查用的 URL（默认 204，省钱）
      --bytes <字节数>        探测负载大小，用于把耗时换算成速率（默认 65536）
      --timeout <秒>          单个节点超时（默认 8）
      --state <路径>          状态文件（默认 /var/lib/proxy-quality/state.json，跨重启保留）
      --api-wait <秒>         等 Clash API 就绪的上限（默认 60）
      --samples <次数>        每个候选采样几次取最短（默认 2）
      --dns-server <地址>     探测时解析节点域名的 DNS（默认 223.5.5.5）。
                              必须显式指定：系统解析器走 TUN，会把查询绕回
                              运行中的客户端，实测给每个域名节点加 5 秒。
      --min-dwell <秒>        切换后最小驻留时间（默认 1200）
      --improvement <比例>    新节点需优于当前的比例才切（默认 0.25）
      --alpha <比例>          EWMA 系数。默认不填：由 --interval/--tau 推导
      --interval <秒>         探测间隔，用于推导 α（默认 0 = 不推导，α 取 0.4）
      --tau <秒>              EWMA 时间常数（默认 3000 = 50min）
      --ttl <秒>              不在候选里时评分保留多久（默认 86400）
      --exclude-suffix <后缀> 跳过 tag 以该后缀结尾的候选（可重复，如 -v6）
      --quick                只测当前节点做存活检查：正常就静默退出，
                             连续失败 --quick-fails 次才切到历史评分最优
      --quick-fails <次数>    连续失败多少次算「死」（默认 2）。快速模式下当前节点
                              达到该次数就切走，并且连续失败达到该次数的节点不再被
                              选为新目标。EWMA 只代表历史吞吐，不代表现在还活着，
                              两件事不能混在一个排序键里。
      --dry-run              只测不切

    说明:
      · 每个候选测的都是全新会话（临时实例里切 selector 后首连），测的是首次
        连接代价，不是热会话上的往返；
      · 候选名单从运行中客户端的 Clash API 现读，不在 nix 里写死节点名；
      · 只驱动 selector 组；urltest/url-test 组不可写，会直接退出。
    EOF
    }

    while [ $# -gt 0 ]; do
      case "$1" in
        --config)      config="$2"; shift 2 ;;
        --group)       group="$2"; shift 2 ;;
        --group-file)  group_file="$2"; shift 2 ;;
        --client)      client="$2"; shift 2 ;;
        --url)         url="$2"; shift 2 ;;
        --quick-url)   quick_url="$2"; shift 2 ;;
        --bytes)       bytes="$2"; shift 2 ;;
        --timeout)     timeout_s="$2"; shift 2 ;;
        --state)       state="$2"; shift 2 ;;
        --api-wait)    api_wait="$2"; shift 2 ;;
        --dns-server)  dns_server="$2"; shift 2 ;;
        --samples)     samples="$2"; shift 2 ;;
        --min-dwell)   min_dwell="$2"; shift 2 ;;
        --improvement) improvement="$2"; shift 2 ;;
        --alpha)       alpha="$2"; shift 2 ;;
        --interval)    interval_s="$2"; shift 2 ;;
        --tau)         tau_s="$2"; shift 2 ;;
        --ttl)         ttl="$2"; shift 2 ;;
        --exclude-suffix) excludes+=("$2"); shift 2 ;;
        --quick)       quick=1; shift ;;
        --quick-fails) quick_fails="$2"; shift 2 ;;
        --dry-run)     dry_run=1; shift ;;
        -h|--help)     usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
      esac
    done

    # α = 1 − exp(−Δt/τ)：由探测间隔和时间常数推导，而不是钉死一个数。
    # 钉死 α 的后果是记忆长度随 interval 漂移：同样 α=0.4，10min 间隔只记 20 分钟、
    # 30min 间隔记一小时，同一个 25% 阈值在两台机器上含义不同。
    if [ -z "$alpha" ]; then
      if [ "$interval_s" -gt 0 ] && [ "$tau_s" -gt 0 ]; then
        alpha="$(awk -v dt="$interval_s" -v t="$tau_s" 'BEGIN{ printf "%.4f", 1 - exp(-dt / t) }')"
      else
        alpha=0.4
      fi
    fi

    [ -n "$config" ] || { echo "--config 必填" >&2; exit 2; }

    # 全量评分和存活检查是两个 timer，会撞在同一秒；用文件锁把 state 的
    # 读-改-写串行化，避免互相覆盖。锁跟着 state 文件走，不跟目录走：同一目录
    # 放多份 state 时不该互相串行，也不该往共享目录里丢一个公共 lock 文件。
    #
    # state 目录要私有（文件里有节点名），但**只在目录不存在时**建 0700：
    # 对已存在的目录 chmod 是灾难性副作用 —— 2026-11-10 实测 `--state /tmp/x.json`
    # 把宿主 /tmp 改成 700，之后所有 mkdtemp 都 EACCES，整机工具链全挂。
    # 已存在的目录只警告、不改权限；真实部署路径由 systemd 的
    # StateDirectoryMode=0700 保证。
    state_dir="$(dirname "$state")"
    if [ -d "$state_dir" ]; then
      state_mode="$(stat -c '%a' "$state_dir")"
      if [ $(( 0$state_mode & 077 )) -ne 0 ]; then
        echo "警告：$state_dir 权限 $state_mode（组/其他可访问），不改动它" >&2
      fi
    else
      install -d -m 0700 "$state_dir"
    fi
    exec 9>"$state.lock"
    flock -w 60 9 || { echo "另一个探测还在跑，跳过本次" >&2; exit 0; }

    # 组名：文件每行一个，全部处理。--group 只在这台机器还没落组名文件时兜底 ——
    # 组名不进仓库，所以文件优先。
    if [ -s "$group_file" ]; then
      groups="$(tr -d '\r' < "$group_file" | grep -v '^[[:space:]]*$')"
      echo "组名来自 $group_file"
    else
      groups="$group"
    fi
    if [ -z "$groups" ]; then
      echo "没有组名：$group_file 不存在/为空，也没给 --group，跳过本次探测" >&2
      exit 0
    fi
    [ -r "$config" ] || { echo "读不到客户端配置: $config" >&2; exit 1; }

    # 方言识别：mihomo 是 YAML 且顶层有 proxies / external-controller；
    # sing-box 是 JSON，API 在 experimental.clash_api 下。
    if [ "$client" = auto ]; then
      if [ "$(yq eval 'has("proxies") and has("external-controller")' "$config" 2>/dev/null)" = "true" ]; then
        client=mihomo
      else
        client=sib
      fi
    fi

    if [ "$client" = mihomo ]; then
      api="$(yq eval '."external-controller" // ""' "$config" 2>/dev/null)"
      secret="$(yq eval '.secret // ""' "$config" 2>/dev/null)"
    else
      api="$(jq -r '.experimental.clash_api.external_controller // empty' "$config")"
      secret="$(jq -r '.experimental.clash_api.secret // empty' "$config")"
    fi
    # 兼容写成 http://host:port 的形式；unix socket 形式本脚本不支持（要 --unix-socket）。
    api="''${api#http://}"
    api="''${api#https://}"
    case "$api" in
      /*) echo "external-controller 是 unix socket（$api），本脚本只支持 TCP，跳过" >&2; exit 0 ;;
    esac
    if [ -z "$api" ]; then
      if [ "$client" = mihomo ]; then
        echo "mihomo 没开 external-controller，无法探测；在 extraConfig 里加 external-controller: 127.0.0.1:9090" >&2
      else
        echo "客户端没开 clash_api，无法探测" >&2
      fi
      exit 0
    fi
    echo "客户端方言: $client，API: $api"
    base="http://$api"
    auth=()
    [ -n "$secret" ] && auth=(-H "Authorization: Bearer $secret")

    # sib 是 Type=simple：systemd 认为「已启动」时进程可能还没监听端口。
    # 开机或重建时本服务与 sib 同一秒被拉起，会扑空；先等 API 就绪，
    # 别把「还没起来」误报成「没这个组」。
    deadline=$(( $(date +%s) + api_wait ))
    until curl -fsS --max-time 2 "''${auth[@]}" "$base/version" >/dev/null 2>&1; do
      if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "Clash API $base 等了 ''${api_wait}s 仍不可达，跳过本次探测" >&2
        exit 1
      fi
      sleep 2
    done

    # ── 临时探测实例（两个方言共用一套）────────────────────────────
    # 一个组起一次：把该组的全部候选装进一个临时客户端实例，用 selector 逐个
    # 切过去再打一发。切过去之后该节点没有任何复用连接，等价于冷启动。
    # 三种失败在这里被分开，见文件头的说明。
    probe_pid=""
    probe_socks=""
    probe_ctl=""
    probe_api=""

    probe_stop() {
      [ -n "$probe_pid" ] || return 0
      kill "$probe_pid" 2>/dev/null || true
      wait "$probe_pid" 2>/dev/null || true
      probe_pid=""
    }

    # 候选必须能单独拨出去：嵌套分组、DIRECT/REJECT/BLOCK 不是可测量的路径。
    # 两个方言都要过这一关 —— 把「切不过去」记成「节点失败」正是要根除的那类误判。
    is_probeable() {
      local t="$1"
      if [ "$client" = mihomo ]; then
        jq -e --arg t "$t" '
          .proxies[] | select(.name == $t)
          | select((.type // "" | ascii_downcase) as $ty
                   | ($ty != "direct" and $ty != "reject"))' \
          "$tmp/live.json" >/dev/null 2>&1
      else
        jq -e --arg t "$t" '
          .outbounds[] | select(.tag == $t)
          | select((.type // "" | ascii_downcase) as $ty
                   | ($ty != "direct" and $ty != "block"
                      and $ty != "selector" and $ty != "urltest"))' \
          "$config" >/dev/null 2>&1
      fi
    }

    probe_start() {
      local members_json="$1" try=0 deadline=0
      rm -rf "$tmp/probe-dir"
      mkdir -p "$tmp/probe-dir"
      while [ "$try" -lt 3 ]; do
        try=$((try + 1))
        probe_socks=$(( 20000 + (RANDOM % 20000) ))
        probe_ctl=$(( probe_socks + 1 ))
        probe_api="http://127.0.0.1:$probe_ctl"
        if [ "$client" = mihomo ]; then
          jq --argjson mem "$members_json" --argjson p "$probe_socks" \
             --argjson c "$probe_ctl" --arg dns "$dns_server" '
            {
              "mixed-port": $p,
              "external-controller": ("127.0.0.1:" + ($c | tostring)),
              "allow-lan": false,
              "mode": "rule",
              "ipv6": true,
              "log-level": "error",
              "profile": { "store-selected": false, "store-fake-ip": false },
              "dns": {
                "enable": true,
                "nameserver": [ ("udp://" + $dns) ],
                "proxy-server-nameserver": [ ("udp://" + $dns) ]
              },
              "proxies": [ .proxies[] | select(.name as $n | ($mem | index($n)) != null) ],
              "proxy-groups": [
                { "name": "PROBE", "type": "select",
                  "proxies": [ .proxies[] | select(.name as $n | ($mem | index($n)) != null) | .name ] }
              ],
              "rules": [ "MATCH,PROBE" ]
            }' "$tmp/live.json" > "$tmp/probe.conf"
          chmod 0600 "$tmp/probe.conf"
          mihomo -d "$tmp/probe-dir" -f "$tmp/probe.conf" > "$tmp/probe.log" 2>&1 &
        else
          # 显式指定解析器：本机 DNS 走 TUN（fakeip），用系统解析器解析节点域名
          # 会绕回运行中的客户端。实测这一步能给 hy2 加 5 秒（5900ms → 790ms），
          # 于是「冷启动慢」有一大半是探测自己造成的，不是节点。
          jq --argjson mem "$members_json" --argjson p "$probe_socks" \
             --argjson c "$probe_ctl" --arg dns "$dns_server" '
            {
              log: { level: "error" },
              dns: { servers: [ { tag: "probe-dns", type: "udp", server: $dns } ] },
              inbounds: [
                { type: "mixed", tag: "probe-in", listen: "127.0.0.1", listen_port: $p }
              ],
              outbounds: (
                [ { type: "selector", tag: "PROBE", outbounds: $mem } ]
                + [ .outbounds[] | select(.tag as $t | ($mem | index($t)) != null) ]
                + [ { type: "direct", tag: "direct" } ]
              ),
              route: { final: "PROBE", default_domain_resolver: "probe-dns" },
              experimental: {
                clash_api: { external_controller: ("127.0.0.1:" + ($c | tostring)) }
              }
            }' "$config" > "$tmp/probe.conf"
          chmod 0600 "$tmp/probe.conf"
          sing-box run -D "$tmp/probe-dir" -c "$tmp/probe.conf" > "$tmp/probe.log" 2>&1 &
        fi
        probe_pid=$!
        deadline=$(( $(date +%s) + 10 ))
        while :; do
          if curl -fsS --max-time 1 "$probe_api/version" >/dev/null 2>&1; then
            return 0
          fi
          kill -0 "$probe_pid" 2>/dev/null || break
          [ "$(date +%s)" -lt "$deadline" ] || break
          sleep 0.2
        done
        probe_stop
        echo "临时探测实例起不来（第 $try 次，端口 $probe_socks）" >&2
        tail -n 3 "$tmp/probe.log" >&2 || true
      done
      return 1
    }

    probe_select() {
      curl -fsS -X PUT -H 'Content-Type: application/json' \
        -d "$(jq -cn --arg n "$1" '{name:$n}')" "$probe_api/proxies/PROBE" >/dev/null 2>&1
    }

    tmp="$(mktemp -d)"
    trap 'probe_stop; rm -rf "$tmp"' EXIT

    # mihomo 的配置是 YAML。候选筛选（is_probeable）和临时实例都要读它的结构化
    # 内容，转一次 JSON 共用 —— 必须在这里做，不能等 probe_start：筛选先于它。
    if [ "$client" = mihomo ]; then
      yq -o=json '.' "$config" > "$tmp/live.json"
    fi

    # 一个组跑一遍：候选、评分、驻留都按组隔离（state 以组名为 key）。
    process_group() {
      group="$1"
      local enc="" group_json="" gtype="" actual="" members="" now=0 live_json=""
      local results="$tmp/results.jsonl"
      local tag="" skip=0 suf="" t0=0 t1=0 ok=0 ms=0 score=0 row=""
      local prev="" bypass=0 cur="" since=0 best="" best_ewma=0 cur_ewma=0 cur_fails=0
      local switch=0 reason="" probe_target="" members_json=""
      local filtered="" round=0 sample_ok=0 s_ms=0
      local -A best_ms=() seen_ok=()

      # 组名可能含非 ASCII，路径段必须百分号编码。
      enc="$(jq -rn --arg s "$group" '$s|@uri')"
      if ! group_json="$(curl -fsS "''${auth[@]}" "$base/proxies/$enc" 2>/dev/null)"; then
        echo "Clash API 已就绪，但取不到组 $group（组名不对，或该组不存在）" >&2
        return 1
      fi
      gtype="$(jq -r '.type' <<<"$group_json")"
      if [ "$gtype" != "Selector" ]; then
        echo "组 $group 是 $gtype，只有 selector 能被外部切换；跳过" >&2
        return 0
      fi

      # 当前候选集。best 只能在这里面挑：state 里可能还留着刚退役、仍在保鲜期
      # 内的条目，拿它去 PUT 客户端会回 400（2026-11-06 踩过）。
      live_json="$(jq -c '[.all[]?]' <<<"$group_json")"

      # 客户端里的真实选择才是事实来源：sib 重启后会回到配置里的默认节点，
      # 而 state 里的 current 还停在上次切到的节点上。每轮都以 API 的 now 为准。
      actual="$(jq -r '.now // empty' <<<"$group_json")"

      if [ "$quick" = 1 ]; then
        # 存活检查：只测当前节点，把「节点死了没人发现」的窗口压到快速周期。
        if [ -z "$actual" ]; then
          echo "组 $group 当前没有选中节点，快速检查无事可做" >&2
          return 0
        fi
        members="$actual"
      else
        members="$(jq -r '.all[]?' <<<"$group_json")"
        if [ -z "$members" ]; then
          echo "组 $group 没有成员" >&2
          return 0
        fi
      fi

      now="$(date +%s)"
      : > "$results"

      # 存活检查用便宜的 URL：它是每分钟一次，拿几百 KB 的吞吐探测去跑会白烧流量。
      if [ "$quick" = 1 ]; then
        probe_target="$quick_url"
      else
        probe_target="$url"
      fi

      # ── 候选筛选（只做一次，别在每个采样轮里重复打日志）────────────
      while IFS= read -r tag; do
        [ -n "$tag" ] || continue
        skip=0
        for suf in ''${excludes[@]+"''${excludes[@]}"}; do
          case "$tag" in *"$suf") skip=1 ;; esac
        done
        if [ "$skip" = 1 ]; then
          echo "跳过 $tag：命中排除后缀" >&2
          continue
        fi
        if ! is_probeable "$tag"; then
          # 嵌套分组 / DIRECT / REJECT / BLOCK：能选但不代表一条可测的路径。
          echo "跳过 $tag：不是可测节点" >&2
          continue
        fi
        filtered="$filtered$tag"$'\n'
      done <<< "$members"

      if [ -z "$filtered" ]; then
        echo "组 $group 没有可测的候选（$members 全部被跳过）" >&2
        return 0
      fi

      members_json="$(jq -Rn --arg s "$filtered" '$s | split("\n") | map(select(length > 0))')"
      if ! probe_start "$members_json"; then
        # 实例起不来是探测自身的问题，不能记成节点失败 —— 直接跳过这一组。
        echo "临时探测实例起不来，跳过组 $group（本轮不写任何 fails）" >&2
        return 1
      fi

      # ── 采样：轮转，不是「一个候选连打 N 次」──────────────────────
      # 单次采样抖动很大（同一节点 0.9s 与 4.3s 都出现过），所以取最短：节点
      # "能不能快"比"这次快不快"更能反映可用性，偶发拥塞交给上层 EWMA 平滑。
      # 但必须轮转着打：连打会让第 2 次复用刚建立的隧道，取最短就等于按热会话
      # 排序 —— 而这条线的分水岭恰恰是冷启动（实测 5.6s vs 0.2s）。轮转时每个
      # 采样前面都刚切过别的节点，隧道是凉的。
      round=0
      while [ "$round" -lt "$samples" ]; do
        round=$((round + 1))
        while IFS= read -r tag; do
          [ -n "$tag" ] || continue
          if ! probe_select "$tag"; then
            echo "跳过 $tag：临时实例里切不到它（不计入 fails）" >&2
            continue
          fi
          t0="$(date +%s%N)"
          sample_ok=0
          if timeout "$timeout_s" curl -fsS -o /dev/null --max-time "$timeout_s" \
               -x "socks5h://127.0.0.1:$probe_socks" "$probe_target" >/dev/null 2>&1; then
            sample_ok=1
          fi
          t1="$(date +%s%N)"
          s_ms=$(( (t1 - t0) / 1000000 ))
          [ "$s_ms" -gt 0 ] || s_ms=1
          if [ "$sample_ok" = 1 ]; then
            seen_ok[$tag]=1
            if [ -z "''${best_ms[$tag]:-}" ] || [ "$s_ms" -lt "''${best_ms[$tag]}" ]; then
              best_ms[$tag]="$s_ms"
            fi
          fi
        done <<< "$filtered"
      done

      # 临时实例只服务这一个组，测完立刻收掉，别让它继续占端口。
      probe_stop

    while IFS= read -r tag; do
      [ -n "$tag" ] || continue
      ok=0
      ms=0
      if [ -n "''${seen_ok[$tag]:-}" ]; then
        ok=1
        ms="''${best_ms[$tag]}"
      fi

      # 分数 = 字节/秒（失败为 0）。大文件探测时它逼近吞吐，小文件时它同时惩罚
      # 冷启动：同样 64KB，热会话 0.2s 与冷启动 5.6s 差 28 倍。
      score="$(awk -v b="$bytes" -v m="$ms" -v ok="$ok" 'BEGIN{
        if (ok == 1 && m > 0) printf "%.0f", b * 1000 / m; else printf "0"
      }')"

      jq -cn --arg t "$tag" --argjson s "$score" --argjson ms "$ms" --argjson ok "$ok" \
        '{tag:$t, score:$s, ms:$ms, ok:$ok}' >> "$results"
    done <<< "$filtered"

      [ -f "$state" ] || echo '{}' > "$state"

    while IFS= read -r row; do
      tag="$(jq -r '.tag' <<<"$row")"
      score="$(jq -r '.score' <<<"$row")"
      ms="$(jq -r '.ms' <<<"$row")"
      ok="$(jq -r '.ok' <<<"$row")"
      # quick 轮只更新存活信号（fails/ok/last_seen），绝不写 ewma/ms：
      # 它打的是 quick-url（204），采样频率还是全量轮的 10–30 倍。写进来等于
      # 把「延迟样本」和「吞吐样本」混成一个数，同组节点之间比较的就不是同一件事了。
      jq --arg g "$group" --arg t "$tag" --argjson s "$score" \
         --argjson ok "$ok" --argjson ms "$ms" --argjson a "$alpha" \
         --argjson quick "$quick" --argjson now "$now" '
        .[$g] //= { current: null, since: 0, nodes: {} }
        | .[$g].nodes[$t] //= {}
        | .[$g].nodes[$t].last_seen = $now
        | .[$g].nodes[$t].fails =
            (if $ok == 1 then 0 else ((.[$g].nodes[$t].fails // 0) + 1) end)
        | .[$g].nodes[$t].ok = $ok
        | if $quick == 1 then .
          else (.[$g].nodes[$t].ms = $ms
                | .[$g].nodes[$t].ewma =
                    (if (.[$g].nodes[$t].ewma // null) == null
                     then $s
                     else ($a * $s + (1 - $a) * .[$g].nodes[$t].ewma) end))
          end
      ' "$state" > "$state.next" && mv "$state.next" "$state"
    done < "$results"

    # ── 评分表按「候选 + 保鲜期」修剪 ────────────────────────────────────
    # 候选是运行中客户端的 .all；节点退役后评分不该永久留着 —— best 取 state
    # 全集的最高分时，退役节点的高分条目会压住仍在服役的候选，PUT 还会 400
    # （2026-11-06 实测）。但也不能一离开候选就删：v6 掉线时 -v6 节点整组消失，
    # 回来时从零重算，历史全丢（2026-11-10 实测）。折中：不在候选里、但 TTL 内
    # 测过的条目留着，只让 best 在候选集内选（见上方 live_json）。
    # quick 模式只测当前节点、手里没有完整候选集，修剪会把其它节点全删掉 —— 跳过。
    if [ "$quick" = 0 ]; then
      jq --arg g "$group" --arg all "$members" --argjson now "$now" --argjson ttl "$ttl" '
        ($all | split("\n") | map(select(length > 0))) as $live
        | .[$g].nodes = ((.[$g].nodes // {}) | with_entries(
            select((.key as $k | $live | index($k))
                   or ((.value.last_seen // 0) >= ($now - $ttl)))))
      ' "$state" > "$state.next" && mv "$state.next" "$state"
    fi

    # 客户端里的真实选择才是事实来源：sib 重启后会回到配置里写的默认节点，
    # 而 state 里的 current 还停在上次切到的节点上。只在 state 为空时现读一次
    # 会漏掉这种重置 —— 之后一直以为自己在用 A、实际跑着 B。
    prev="$(jq -r --arg g "$group" '.[$g].current // empty' "$state")"
    bypass=0
    if [ "$actual" != "$prev" ]; then
      # 选择被外部改过（客户端重启、手工切换）：以实际为准，重置驻留起点，
      # 但本轮跳过驻留检查 —— 驻留期只防我们自己抖动，不该拦住「回到当前最优」。
      if [ -n "$actual" ]; then
        jq --arg g "$group" --arg c "$actual" --argjson now "$now" \
          '.[$g].current = $c | .[$g].since = $now' "$state" > "$state.next" \
          && mv "$state.next" "$state"
      fi
      cur="$actual"
      since="$now"
      bypass=1
    else
      cur="$actual"
      since="$(jq -r --arg g "$group" '.[$g].since // 0' "$state")"
    fi
    # best 只在当前候选里挑（live_json）：state 里可能还留着保鲜期内的退役条目。
    #
    # fails 是硬门槛，不是排序键的一部分。只按 ewma 排序的后果（2026-12-08 实测）：
    # 港节点整台服务挂掉（ping 通、443/8900/12001 全闭），但它的 ewma 是死之前
    # 攒下来的最高分（港-tuic-v6 288022 / 港-hy2-v6 282195，活着的 美-1-tuic
    # 只有 207683）。于是 quick 每 57 秒在「港-tuic-v6 ↔ 港-hy2-v6」之间来回切，
    # 一小时切了 17 次，从没去看过活着但评分更低的美节点 —— 两个死节点轮流当
    # 「历史最优」。ewma 的 α 由 --interval/--tau 推导（30min/50min → α≈0.45），
    # 死节点要连掉三轮才让位，实测从整台挂掉到自动切走用了 75 分钟。
    #
    # 全量轮的门槛是 0 而不是「< quick-fails」：这一轮的测量刚刚发生，fails >= 1
    # 就是「现在测不通」，不该再给它一次当目标的机会（否则第一轮挂掉时它会因为
    # 只有 1 次失败而继续被选中，白等 30 分钟）。恢复靠下一轮测通把 fails 清零。
    best="$(jq -r --arg g "$group" --argjson live "$live_json" '
      .[$g].nodes | to_entries
      | map(select(.value.ewma > 0
                   and (.value.fails // 0) == 0
                   and (.key as $k | $live | index($k))))
      | sort_by(-.value.ewma) | .[0].key // empty' "$state")"

    if [ -z "$best" ]; then
      echo "所有候选都失败，保持当前选择（$cur）"
      return 0
    fi

    cur_ewma="$(jq -r --arg g "$group" --arg c "$cur" '.[$g].nodes[$c].ewma // 0' "$state")"
    cur_fails="$(jq -r --arg g "$group" --arg c "$cur" '.[$g].nodes[$c].fails // 0' "$state")"
    best_ewma="$(jq -r --arg g "$group" --arg b "$best" '.[$g].nodes[$b].ewma // 0' "$state")"

    if [ "$quick" = 1 ]; then
      # 正常就静默：这个 timer 每分钟跑一次，不该刷日志。
      if [ "$cur_fails" -lt "$quick_fails" ]; then
        return 0
      fi
      # 连续失败才算死。切到历史评分最优（排除当前，同样只限候选集，
      # 同样要求没被判死 —— 否则就是从一个死节点切到另一个死节点），
      # 不受驻留期约束。
      best="$(jq -r --arg g "$group" --arg c "$cur" --argjson live "$live_json" --argjson maxf "$quick_fails" '
        .[$g].nodes | to_entries
        | map(select(.value.ewma > 0 and .key != $c
                     and (.value.fails // 0) < $maxf
                     and (.key as $k | $live | index($k))))
        | sort_by(-.value.ewma) | .[0].key // empty' "$state")"
      if [ -z "$best" ]; then
        echo "当前节点 $cur 连续失败 $cur_fails 次，且没有别的候选可用（其余候选都已连续失败 $quick_fails 次以上）" >&2
        return 1
      fi
    else
      echo "组 $group 本次测量："
      jq -r --arg g "$group" '
        .[$g].nodes | to_entries | sort_by(-.value.ewma)[]
        | "  \(.key)\t\(.value.ms)ms\tewma=\(.value.ewma|floor)\tfails=\(.value.fails)"' "$state"
    fi

    switch=0
    reason=""
    if [ "$quick" = 1 ]; then
      switch=1; reason="存活检查连续失败 $cur_fails 次"
    elif [ -z "$cur" ]; then
      switch=1; reason="没有当前选择"
    elif [ "$best" = "$cur" ]; then
      :
    elif [ "$cur_fails" -ge 2 ]; then
      switch=1; reason="当前节点连续失败 $cur_fails 次"
    elif awk -v b="$best_ewma" -v c="$cur_ewma" -v i="$improvement" \
           'BEGIN{exit !(b > c * (1 + i))}'; then
      if [ "$bypass" = 1 ] || [ $(( now - since )) -ge "$min_dwell" ]; then
        # 当前节点可能是没测过的（DIRECT、刚被跳过）：没有 ewma 时按「无评分」说，
        # 别去算 (b/c-1) —— c=0 会直接除零。
        switch=1; reason="优于当前 $(awk -v b="$best_ewma" -v c="$cur_ewma" 'BEGIN{
          if (c <= 0) printf "∞（当前无评分）"; else printf "%.0f%%", (b/c-1)*100 }')"
      else
        echo "$best 更快但还在驻留期（$(( now - since ))s / ''${min_dwell}s）"
      fi
    fi

    if [ "$switch" = 0 ]; then
      echo "保持 $cur"
      return 0
    fi

    echo "切换 $cur -> $best（$reason）"
    if [ "$dry_run" = 1 ]; then
      echo "dry-run：不实际切换"
      return 0
    fi

    if curl -fsS -X PUT "''${auth[@]}" -H 'Content-Type: application/json' \
         -d "$(jq -cn --arg n "$best" '{name:$n}')" \
         "$base/proxies/$enc" >/dev/null; then
      jq --arg g "$group" --arg b "$best" --argjson now "$now" \
        '.[$g].current = $b | .[$g].since = $now' "$state" > "$state.next" \
        && mv "$state.next" "$state"
    else
      echo "切换失败" >&2
      # 切不过去说明这个 tag 不可切（已退役 / 嵌套组 / 名字变了）。删掉它的评分，
      # 否则下一轮 best 还是它，驻留期一过再次失败，形成死循环。上面的候选修剪
      # 已经覆盖「退役」这一种，这里是兜底：任何原因导致的死 tag 都不许霸榜。
      jq --arg g "$group" --arg b "$best" 'del(.[$g].nodes[$b])' "$state" > "$state.next" \
        && mv "$state.next" "$state"
      return 1
    fi
    }

    rc=0
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      process_group "$g" || rc=1
    done <<< "$groups"

    # ── 组本身也会退役 ────────────────────────────────────────────────
    # 上面的修剪（TTL / 候选集）只作用于「当轮被处理的组」，而能被处理的组
    # 只有 group 文件里那几行。一行删掉之后，state 里那一组就没有任何代码路径
    # 会再碰到它：成员评分、current、since 原样留着，下一个人看 state.json 会
    # 以为那个组还在服役（2026-12-09 实测：group 文件只剩一组，state 里另外
    # 三个组整组残留，其中还带着已退役节点攒下的最高分）。
    # group 文件是唯一事实源：不在里面就不该留在 state 里。
    if [ -f "$state" ]; then
      jq --arg all "$groups" '
        ($all | split("\n") | map(select(length > 0))) as $live
        | with_entries(select(.key as $k | $live | index($k)))
      ' "$state" > "$state.next" && mv "$state.next" "$state"
    fi
    exit "$rc"
  '';

  meta = {
    description = "按实测冷启动可用性选择代理节点（Clash API）";
    mainProgram = "proxy-quality";
  };
}
