{ ... }:
final: prev:
let
  # ── 万相 LTS 三元模型（3gram）──
  #
  # ⚠️ 上游**原地覆盖**这个 release asset（同一个 tag、同一个文件名，内容
  #    换掉），所以它不能做 flake input：narHash 一旦对不上，整个 flake 求值
  #    就失败 —— 连不装 rime 的机器也 `nixos-rebuild` 不了（2026-10-26 实测
  #    同一 URL 前后三次抓到的 narHash 各不相同，nova13 因此卡在 eval）。
  #
  # 用普通 fetchurl 固定内容：上游再换也不影响构建，只影响「主动升级」这一步。
  # 文件 418MB，务必推 cachix，否则每台机器每次升级都要回源重下：
  #
  #   升级步骤
  #     1) nix store prefetch-file --json --name amz.gram <下面的 url>  # 取新 hash
  #     2) 改下面的 hash
  #     3) nix build --no-link --print-out-paths --impure --expr \
  #          'with import <nixpkgs> {}; fetchurl { url = "<上面的 url>"; hash = "<新 hash>"; }'
  #     4) cachix push zrubing <上一步输出的 store 路径>
  #
  # 校验：文件头必须是 `Rime::Grammar/1.0`。拿错文件时 librime 只在输入法
  # 加载阶段报错，看不出是数据文件的问题。
  wanxiang-gram = prev.fetchurl {
    name = "amz-v2n3m1-zh-hans.gram";
    url = "https://github.com/amzxyz/RIME-LMDG/releases/download/LTS/wanxiang-lts-zh-hans.gram";
    hash = "sha256-40UAq0RibcA5oGQXkuy6mKtjMHZG6z0pGGvlZgj/4JQ=";
  };

  rime-ice = prev.callPackage ./rime-ice.nix { };

  # rime-ice 数据目录 + 语法模型，合成唯一一份 shared_data_dir。
  #
  # 模型放在 shared 而不是两家的 user_data_dir：librime 的 ResourceResolver
  # 先查 user_data_dir，找不到再回退 shared_data_dir（src/rime/service.cc 的
  # CreateResourceResolver 用的是 FallbackResourceResolver），所以 fcitx5-rime
  # 和 emacs-rime 都能命中同一个 store 文件，不用往两处用户目录各放 418MB。
  rime-data-wanxiang = prev.runCommand "rime-data-wanxiang" { } ''
    mkdir -p $out/share/rime-data
    ln -s ${rime-ice}/share/rime-data/* $out/share/rime-data/
    ln -s ${wanxiang-gram} $out/share/rime-data/amz-v2n3m1-zh-hans.gram
  '';
in
{
  inherit rime-ice rime-data-wanxiang;
}
