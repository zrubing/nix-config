# 微信 Linux 4.x 的「复制图片」不往剪贴板写像素：它把落盘缓存文件以 URI 列表
# 的形式放进去。实测该次复制的 target 集合是
#   text/plain, text/uri-list, text/x-moz-url, x-special/gnome-copied-files
# 没有 image/*。于是按 image/png 取数据的目标（浏览器、Feishu、GIMP 等）什么
# 也拿不到，表现为 Ctrl+V 无反应；cliphist 也只能存下一条路径文本。
#
# 本脚本是 `wl-paste --type text/uri-list --watch` 的回调：只在剪贴板内容是
# **单个** file:// URI、指向微信 RWTemp 下的图片文件时，把图片解码成 PNG，再以
# image/png 重新写回剪贴板。
#
# 取舍：重新写入会替换掉原来的 URI 列表，"粘贴为文件"语义随之丢失。RWTemp 是
# 微信自己的临时目录（会被清理），那里的路径本来就不能长期粘贴，所以优先保证
# "粘贴为图片"可用。匹配限定在 */temp/RWTemp/*，在文件管理器里正常复制图片文件
# 不受影响。

set -euo pipefail

# 服务场景下 stderr 进 journal：排查“为什么没转换”时先看这里。
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

mapfile -t uris < <(tr -d '\r' | sed '/^[[:space:]]*$/d')
log "event: ${#uris[@]} uri(s), first='${uris[0]:-<empty>}'"

# 多文件复制（文件管理器多选、微信一次复制多张）不接管。
[[ ${#uris[@]} -eq 1 ]] || exit 0

uri=${uris[0]}
[[ $uri == file://* ]] || {
  log "skip: not a file:// URI"
  exit 0
}

path=${uri#file://}
[[ $path == */temp/RWTemp/* ]] || {
  log "skip: not under WeChat RWTemp"
  exit 0
}
[[ -f $path ]] || {
  log "skip: file gone: $path"
  exit 0
}

case ${path,,} in
  *.png | *.jpg | *.jpeg | *.gif | *.webp | *.bmp | *.tif | *.tiff) ;;
  *) exit 0 ;;
esac

# 剪贴板已经是原生图片（源程序自己写了 image/png）时不要覆盖。
if wl-paste --list-types 2>/dev/null | grep -qx 'image/png'; then
  log "skip: clipboard already offers image/png"
  exit 0
fi

# URI 里的 %XX（空格等）要还原。先把反斜杠加倍，免得文件中字面的反斜杠被
# printf 的 %b 当成转义序列吃掉。
escaped=${path//\\/\\\\}
decoded=$(printf '%b' "${escaped//%/\\x}")

magick -- "$decoded" png:- | wl-copy --type image/png
log "converted: $decoded -> image/png"
