# 微信（X11 客户端）Ctrl+V 读的是 X11 的 CLIPBOARD，而 Wayland→X11 的剪贴板桥接
# 在 xwayland-satellite 0.8.3 里走 wl_data_device：只有「X11 窗口持有键盘焦点」时
# 拿到的那次 selection 才有 data_offer。
#
# 真实时序因此是：
#   1. 在 Wayland 程序里截图/复制（焦点在 Wayland，卫星拿不到 data_offer）；
#   2. 切到微信（焦点回到 X11），卫星这时才开始接这次 selection，晚了一代；
#   3. Ctrl+V：卫星手里要么是上一代的 MIME 列表，要么是已经失效的 offer。
# 前者的日志是 "refusing selection request because given atom could not be found
# (image/png)"，后者是 "Got selection request for target image/png" 之后 X11 侧
# 只读到 0 字节。两种情况微信都认为剪贴板里没有图片，按 Ctrl+V 毫无反应。
# 卫星把状态镜像回 Wayland（X11→W）之后还会停在一代旧状态上，进一步恶化。
#
# 对策：不动卫星，在 X11 侧自己维护一个**活着**的 CLIPBOARD owner。Wayland 剪贴板
# 一变，就按下面这个优先级挑一个类型，用 xclip 把同样的字节挂到 X11 CLIPBOARD
# （xclip 会 fork 成守护进程一直持有数据，默认无限次 loops）：
#
#   image/png > text/uri-list > text/plain;charset=utf-8 > text/plain > UTF8_STRING
#
# 挑一个而不是全挂：xclip 一次只能当一个 target 的 owner（多个 -t 只有最后一个生效），
# 而微信贴图只要 image/png、贴字只要 UTF8_STRING，按内容挑最具体的那个就够。
#
# 去重：卫星会把 X11 侧的选择再镜像回 Wayland，那会再次触发本脚本；用
# (target, 内容 sha256) 比对，同内容在 5 秒内直接退出，避免 xclip 与卫星来回抢
# 所有权。只压这么短的窗口是刻意的：服务重启后状态文件还在，若按内容永久去重，
# 重启后第一次复制会以为「已经推过」而不再起 xclip，X11 侧就又没有 owner 了。
#
# 取舍：xclip 成为 owner 后，X11 侧只剩这一个 target。原来那份「同时带
# text/uri-list + image/png」的多形态剪贴板会被压扁成一个；这与 wechat-image.sh
# 在 Wayland 侧做的是同一个取舍——优先保证「粘贴成内容」可用。

set -euo pipefail

runtime="${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR unset}/clipboard-x11"
mkdir -p "$runtime"
data="$runtime/data"
state="$runtime/state"

# wl-paste --watch 只是「剪贴板变了」的触发源。它喂进来的数据不带类型信息，丢掉后
# 自己重读一次 types，才能按优先级挑（同一次复制可能同时有 image/png 和 text/plain）。
cat >/dev/null

types=$(wl-paste --list-types 2>/dev/null || true)
[ -n "$types" ] || exit 0

pick() {
  local t
  for t in image/png text/uri-list 'text/plain;charset=utf-8' text/plain UTF8_STRING; do
    if printf '%s\n' "$types" | grep -qxF -- "$t"; then
      printf '%s' "$t"
      return 0
    fi
  done
  return 1
}

mime=$(pick) || exit 0

# X11 侧只认 UTF8_STRING 这套老名字（微信请求的正是 UTF8_STRING）。
case "$mime" in
  image/png | text/uri-list) target=$mime ;;
  text/*) target=UTF8_STRING ;;
  *) target=$mime ;;
esac

# `wl-paste` 默认会在输出末尾追加一个换行，只有 `-n` 才原样输出。少了 `-n` 时，
# 每经过一轮「Wayland -> xclip/X11 -> xwayland-satellite 镜像回 Wayland」，内容就
# 多一个 `\n`：下面按内容 sha256 去重的签名每轮都会变，5 秒去重永远命不中，剪贴板
# 被改成「原文 + 几十上百个换行」，并让 cliphist 被同一段文本的副本塞满。此时 Emacs
# 的 `yank`（telega 里 C-y）经 `gui-selection-value` 读到的就是这份带一屏空白的文本。
wl-paste -n --type "$mime" >"$data.new" 2>/dev/null || exit 0
if [ ! -s "$data.new" ]; then
  rm -f "$data.new"
  exit 0
fi

hash=$(sha256sum <"$data.new")
hash=${hash%% *}
sig="$target $hash"
now=$(date +%s)
last_sig=
last_ts=0
if [ -f "$state" ]; then
  read -r last_sig last_ts <"$state" || true
fi
if [ "$sig" = "$last_sig" ] && [ $((now - ${last_ts:-0})) -lt 5 ]; then
  rm -f "$data.new"
  exit 0
fi

mv -f "$data.new" "$data"
printf '%s %s\n' "$sig" "$now" >"$state"

# xclip 自己 fork 成后台 owner；回调必须马上返回，否则会堵住下一次剪贴板事件。
setsid xclip -selection clipboard -t "$target" -i "$data" </dev/null >/dev/null 2>&1 &
