# browseros-neo 的 nix-snapshotter 镜像：镜像里不存任何二进制，只有
# 「这个容器需要哪些 /nix/store 路径」的清单。containerd 的 nix-snapshotter
# 插件在启动容器时把这些 store path 直接挂成 rootfs 的层，所以：
#
#   · 字体、glibc、浏览器在 store 里只有一份，镜像层里没有复制品；
#   · 层的粒度是**单个 store path**，不是 tar（对比 dockerTools 的
#     启发式分桶 + --hard-dereference 展开）；
#   · 升级组件只改清单里的 hash，镜像本身仍是几十 KB。
#
# 代价（明确写下来，避免以后误判）：
#   · 只有 containerd + nix-snapshotter 能跑：podman/docker 不支持自定义
#     snapshotter，这两个运行时看到的是一个空壳镜像；
#   · 没法推到普通 registry 给别人用（`copyToRegistry` 推上去的也是清单，
#     对方没有 nix-snapshotter 就跑不起来）。
#
# 实测（zen14，2026-12-11，nerdctl 2.3.0 / nix-snapshotter 0.3.0）：
#   · 镜像 tar 33792 B（33 KiB；`du` 按块算会报 36 KiB），`nix2container load`
#     后 containerd 侧 2.3 MB（元数据），/var/lib/containerd 合计 3.3 MB
#     —— 完整镜像方案是 store 2.1 GiB + podman 2.1 GiB；
#   · MCP 握手 200、`tools/list` 全量返回（浏览器 0.52.1.1 / claw-server
#     0.0.104 是 25 个工具，数目随浏览器版本变，别把数字当契约）、
#     `tabs` 能返回真实页面；
#   · 容器内端口 19010/19110/19210 一次到位，没有宿主机上那种 TIME-WAIT 漂移
#     （supervisor 先等端口全部空出再起浏览器）。
#
# ⚠️ 运行参数是必需的，不是可选优化：
#   --security-opt seccomp=unconfined
#   浏览器是 FHS 包装器（bwrap），要在容器内建 user namespace；containerd
#   默认 seccomp profile 会挡掉，表现为满屏 "bwrap: No permissions to create
#   a new namespace"。docker 镜像里由 browseros-container 模块加同一参数。
#   （/tmp 需要 1777 这一点已经由 scripts.nix 的 entrypoint 自己修掉。）
{
  lib,
  pkgs,
  namespace,
  ...
}:
let
  scripts = import ../browseros-neo-container/scripts.nix { inherit lib pkgs namespace; };
  inherit (scripts) version binPath fontsConf;

  # noVNC 绑 0.0.0.0：容器走 bridge 网络时由 CNI portmap 做 DNAT，投递目标是
  # 容器 eth0 的 IP，绑 127.0.0.1 会直接连不上（2026-12-11 实测：端口映射 000）。
  # 暴露面没有变大 —— 宿主侧只发布 127.0.0.1:6080（见
  # modules/nixos/browseros-neo-container），而容器网段里只有它自己。
  entrypoint = scripts.entrypoint { viewerBind = "0.0.0.0"; };

  # copyToRoot 的语义是「把这个派生的内容铺到镜像 / 下」（去掉 /nix/store 前缀），
  # 所以这里的路径是容器内的路径，不是 store 路径。指向 store 的符号链接由
  # nix-snapshotter 在运行时挂出来的那些路径补齐。
  rootfs = pkgs.runCommand "browseros-neo-nsp-rootfs" { } ''
    mkdir -p $out/etc/fonts $out/etc/ssl/certs $out/home/neo $out/data $out/tmp $out/var/run $out/bin

    cat > $out/etc/passwd <<'EOF'
    root:x:0:0:root:/root:/bin/sh
    neo:x:1000:100::/home/neo:/bin/sh
    EOF
    cat > $out/etc/group <<'EOF'
    root:x:0:
    neo:x:100:
    EOF
    cat > $out/etc/nsswitch.conf <<'EOF'
    hosts: files dns
    EOF
    cat > $out/etc/hosts <<'EOF'
    127.0.0.1 localhost
    EOF

    ln -s ${fontsConf} $out/etc/fonts/fonts.conf
    # claw-server 的 reqwest/posthog 直接从系统 CA 目录加载根证书。
    ln -s ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt $out/etc/ssl/certs/ca-certificates.crt

    chmod 1777 $out/tmp
    chmod 0700 $out/data
    ln -s ${pkgs.bash}/bin/bash $out/bin/sh
  '';
in
pkgs.nix-snapshotter.buildImage {
  name = "browseros-neo-headless";
  tag = "${version}-nsp";

  copyToRoot = rootfs;

  config = {
    Entrypoint = [
      "${pkgs.tini}/bin/tini"
      "--"
      "${entrypoint}/bin/neo-entrypoint"
    ];
    WorkingDir = "/home/neo";
    Env = [
      "HOME=/home/neo"
      "USER=neo"
      "LOGNAME=neo"
      "PATH=${binPath}"
      "NEO_DATA_DIR=/data"
      "PUID=1000"
      "PGID=100"
      "NEO_SCREEN=1600x1000"
      "FONTCONFIG_FILE=/etc/fonts/fonts.conf"
      "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"
      "SSL_CERT_DIR=/etc/ssl/certs"
      "CLAW_ANALYTICS_ENABLED=0"
    ];
    ExposedPorts = {
      "6080/tcp" = { };
      "9010/tcp" = { };
    };
  };
}
