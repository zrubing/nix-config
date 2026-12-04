{ ... }:

final: prev:
let
  # EasyTier nightly（构建标识 2.7.1-42f076f2-20261202）。
  #
  # 为什么离开 2.6.4：见 modules/nixos/easytier 的 etFlags 注释 —— 2.6.4 的
  # 候选地址污染 + 「选路只看 cost 不看质量」两个缺陷把 P2P 逼成了永久中继。
  # 2.7.0 修了低延迟优先路由与死链探测，nightly 又叠了 UDP 打洞重试、
  # STUN 映射不一致时的打洞、relay failover（#2774 / #2780 / #2781）。
  #
  # 为什么从 20261108 那一版升上来（2026-12-04）：`hinihao-sg-prod-world` 上
  # `apiserver-svc`（走 ET 隧道的 ClusterIP 路径）3 天 80 次失败，每次都伴随
  # `UdpRcvbufErrors == UdpInErrors` —— 内核在 `easytier-core` 的 UDP socket 上丢包。
  # 实测 208KB 默认缓冲能容纳约 160–185 个包（263–615ms 的流量），而平均速率只有
  # 224–687 包/秒，所以不是缓冲太小，是进程有 300–600ms 级的停顿。
  # ⚠️ 没有一条 changelog 明确写"修复 UDP 接收丢包"，升级是**有依据的推测**，
  #    要用 world 上的 `net-flap-probe` 复测 `UdpRcvbufErrors` 是否归零来验证。
  #    若归零则本仓（zen14/nova13）也该跟进；若没有，则问题在别处，别再盲升。
  #
  # ⚠️ nightly 是**移动 tag**：同名 zip 每天被覆盖。hash 变化会让重建在
  #    fetch 阶段报 hash mismatch —— 这是有意的响铃，不是静默漂移。
  # ⚠️ 资产名跟随 nightly 内部版本号变化（v2.7.0 → v2.7.1）：旧 URL 已 404，
  #    改 hash 时必须同时改 URL。
  # ⚠️ hash 必须用 `fetchzip` 本身取，不能用 `nix-prefetch-url --unpack`：
  #    两者解包实现不同，对同一个 zip 算出不同 NAR hash（2026-12-04 实测）。
  version = "2.7.1-nightly";
  src = prev.fetchzip {
    url = "https://github.com/EasyTier/EasyTier/releases/download/nightly/easytier-linux-x86_64-v2.7.1.zip";
    hash = "sha256-+bfyVIsuoPS/o+wZdeTW0AxqIkbr2FY7aS13qGlut/s=";
    stripRoot = false;
  };
in
{
  easytier = prev.stdenvNoCC.mkDerivation {
    pname = "easytier";
    inherit version src;

    installPhase = ''
      runHook preInstall

      install -Dm755 easytier-linux-x86_64/easytier-core $out/bin/easytier-core
      install -Dm755 easytier-linux-x86_64/easytier-cli $out/bin/easytier-cli

      runHook postInstall
    '';

    meta = (prev.easytier.meta or { }) // {
      homepage = "https://github.com/EasyTier/EasyTier";
      changelog = "https://github.com/EasyTier/EasyTier/releases/tag/nightly";
      mainProgram = "easytier-core";
    };
  };
}
