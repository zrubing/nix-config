# The dsh-blackhole adapter package.
#
# Standalone Nix package that assembles the @jojo/dsh-blackhole dsh plugin:
#   - copies package.json + lib/ (the thin dsh adapters: compaction engine,
#     recall tool, observational-memory workers, /blackhole* commands)
#   - esbuild-bundles pi-blackhole's pure TS core (from the pi-blackhole-src
#     flake input) into lib/core/compile.js (deterministic compile()) and
#     lib/core/recall.js (search/render/drill) so dsh imports the real upstream
#     logic instead of a hand-ported snapshot. Upstream updates = re-pin the
#     flake rev + rebuild.
#   - adds a node_modules shim so bare @deepseek-ai/* imports resolve against
#     the mounted dsh package's own dependency tree. Because the peer IS the
#     runtime — exactly one copy, the kernel's — package.json declares it as
#     `workspace:*`, the dsh-recognized token that app-boot's
#     evaluatePluginCompatibility resolves to the running version. A literal
#     range (the former "^0.1.0") goes stale at every dsh bump and gets the
#     bundle disabled at startup with "incompatible with dsh <version>".
#
# Consumed by pkgs/dsh-local/default.nix, which wraps the result in a dsh bundle:
#   blackholeAdapter = import ./plugins/dsh-blackhole/build.nix { inherit lib pkgs inputs runtimePatched; };
# The generated preset then references the package by name:
#   @jojo/dsh-blackhole/compaction  (compaction isolate)
#   @jojo/dsh-blackhole             (agent scope)
{
  lib,
  pkgs,
  inputs,
  # 打过本地补丁的 installation：裸 @deepseek-ai/* 导入从这里解析。
  runtimePatched,
}:
let
  pibh = inputs.pi-blackhole-src;
  dshNodeModules = "${runtimePatched}/node_modules";
  # Same tarballs and integrity as pi-blackhole's pnpm-lock.yaml.
  agentCore = pkgs.fetchurl {
    url = "https://registry.npmjs.org/@earendil-works/pi-agent-core/-/pi-agent-core-1.9.1.tgz";
    hash = "sha512-CYdxI3X4+q3SBQ4ry/hybpkTr/7SO+EwcWBYgd1pfxfsjazum/u580A/qVU80TC70urepi/h/BmEc0xKy8p6Bw==";
  };
  typebox = pkgs.fetchurl {
    url = "https://registry.npmjs.org/typebox/-/typebox-1.4.9.tgz";
    hash = "sha512-ZGAzjd4RT7qn4w1XmZ/J9tp8xM3rhBUcdJICsFcDhuGIaptSNJ8wbkvWDmi/1Q5Tt7ci41J2Zo4TWibq5F+tsw==";
  };
in
pkgs.runCommand "dsh-blackhole" {
  pname = "dsh-blackhole";
  version = "0.1.0";
  nativeBuildInputs = [ pkgs.esbuild pkgs.nodejs ];
  meta = {
    description = "pi-blackhole adapter for DeepSeek Harness (deterministic compaction, recall, observational memory)";
    license = lib.licenses.mit;
    platforms = lib.platforms.unix;
  };
} ''
  set -euo pipefail
  mkdir -p $out/lib
  # 1) package sources (adapter logic + core pure helpers + shared build script)
  cp --no-preserve=mode ${./package.json} $out/package.json
  cp -r --no-preserve=mode ${./lib}/. $out/lib/
  cp -r --no-preserve=mode ${./scripts}/. $out/scripts/

  # 2) bundle pi-blackhole's pure TS core into lib/core/{compile.js,recall.js}
  #    using the package's OWN build script (single source of truth); the nix
  #    build points PI_BLACKHOLE_SRC at the flake input, a plain `pnpm build`
  #    uses node_modules/pi-blackhole. pi-blackhole is a build-time devDependency
  #    — dsh never imports the pi-extension bundle at runtime.
  mkdir -p "$TMPDIR/agent" "$TMPDIR/typebox"
  tar -xzf ${agentCore} -C "$TMPDIR/agent" --strip-components=1
  tar -xzf ${typebox} -C "$TMPDIR/typebox" --strip-components=1
  ( cd $out && PI_BLACKHOLE_SRC=${pibh} PI_AGENT_DIR="$TMPDIR/agent" TYPEBOX_DIR="$TMPDIR/typebox" \
    DSH_LLM_DIR=${dshNodeModules}/@deepseek-ai/dsh-llm \
    PI_AI_DIR=${dshNodeModules}/@earendil-works/pi-ai bash scripts/build.sh )

  # 3) node_modules shim: resolve @deepseek-ai/* against the dsh package tree
  ln -s ${dshNodeModules} $out/node_modules

  # Exercise the packaged modules against the mounted runtime with a fresh home.
  mkdir -p "$TMPDIR/check"
  ln -s "$out/lib" "$TMPDIR/check/lib"
  cp ${./test.mjs} "$TMPDIR/check/test.mjs"
  node "$TMPDIR/check/test.mjs" --with-host
''
