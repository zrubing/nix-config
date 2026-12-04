# dsh-search-mcp —— 把 DSH 的「DeepSeek 服务端搜索」包成一个 MCP 工具，供 hermes 这类
# 其它 harness 直接调用（modules/home/hermes 把它挂进 `mcp_servers.search`）。
#
# 为什么是独立进程：DSH 的 `/mcp` 端点只发布会话编排工具，`web_search` 是模型侧工具，
# 不在那条协议面上；调用方也不该为了搜一次要求 dsh-web 在跑。MCP 是两边都稳定的边界。
#
# 为什么薄：鉴权、错误分类、`web_search_tool_result` 解析与去重全在
# `@deepseek-ai/dsh-web-search-deepseek` 的 `DeepSeekSearchProvider` 里——与 DSH 自己的
# web seam 用同一个类。本包只写 MCP 的 JSON-RPC 外壳（server.mjs），不产生第二份事实源。
# node_modules 直接链回 runtime 那棵树：包实例单一，不另起一套依赖，也不复制 395MB。
{
  lib,
  inputs,
  system,
}:
let
  # 与 pkgs/dsh-local 用同一份上游 nixpkgs：node 跟 runtime 的构建环境一致。
  upstreamPkgs = import inputs.deepseek-harness.inputs.nixpkgs { inherit system; };
  inherit (upstreamPkgs) nodejs-slim runCommand;

  runtime = inputs.deepseek-harness.packages.${system}.dsh-runtime;

  serve = runCommand "dsh-search-mcp-${runtime.version}" {
    nativeBuildInputs = [ nodejs-slim ];
    meta.description = "MCP server exposing the DeepSeek server-side web_search tool";
  } ''
    mkdir -p $out/lib $out/bin

    # shebang 指向 store 里的 node：进程由调用方（hermes）直接 spawn，不走 PATH。
    {
      printf '#!%s\n' "${nodejs-slim}/bin/node"
      cat ${./server.mjs}
    } > $out/lib/server.mjs
    chmod 755 $out/lib/server.mjs
    cp ${./package.json} $out/lib/package.json

    # ESM 解析：$out/lib/server.mjs 找同目录 node_modules；链回 runtime，包实例单一。
    ln -s ${runtime}/node_modules $out/lib/node_modules
    ln -s $out/lib/server.mjs $out/bin/dsh-search-mcp

    # 构建期两道闸，防的是「上游升级后运行期才炸」：
    #   1. 语法；
    #   2. 规格说明符可解析 + 导出名还在。上游改名/挪包在这里失败，而不是等到某次搜索。
    node --check $out/lib/server.mjs
    printf '%s\n' \
      "import { DeepSeekSearchProvider } from '@deepseek-ai/dsh-web-search-deepseek'" \
      'if (typeof DeepSeekSearchProvider !== "function") process.exit(1)' \
      > $out/lib/import-check.mjs
    node $out/lib/import-check.mjs
    rm $out/lib/import-check.mjs
  '';
in
{
  package = serve;
  # 假 relay 的端到端测试：MCP 形状、上游请求、结果映射、失败语义。
  # `nix build .#checks.x86_64-linux.dsh-search-mcp`。
  test = runCommand "dsh-search-mcp-test" {
    nativeBuildInputs = [ nodejs-slim ];
  } ''
    node ${./test.mjs} ${serve}/bin/dsh-search-mcp
    # 测试的成功标志是「跑完没抛异常」，产物只是一个标记文件。
    touch $out
  '';
}
