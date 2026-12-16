#!/usr/bin/env bash
# 把 OpalDesk 仓库的 site/cast/ 静态前端同步到 iOS App Bundle。
# 与 windows/scripts/sync-frontend.mjs 保持同样的过滤与链接改写策略。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
find_repo_root() {
  local dir="$PROJECT_DIR"
  for _ in 1 2 3 4 5; do
    if [[ -d "$dir/site/cast" ]]; then
      echo "$dir"
      return 0
    fi
    dir="$(dirname "$dir")"
  done
  return 1
}

REPO_ROOT="${OPALDESK_ROOT:-$(find_repo_root || true)}"

SRC_CAST="$REPO_ROOT/site/cast"
SRC_ICON="$REPO_ROOT/site/assets/icon.svg"
DST="$PROJECT_DIR/OpalCast/Resources/cast"

if [[ -z "$REPO_ROOT" || ! -d "$SRC_CAST" ]]; then
  echo "找不到 OpalDesk 前端: $SRC_CAST" >&2
  echo "请设置 OPALDESK_ROOT 指向 OpalDesk 仓库根目录。" >&2
  exit 1
fi

rm -rf "$DST"
mkdir -p "$DST/assets"

# 复制 cast 目录，排除 test/ 与隐藏文件。
find "$SRC_CAST" -mindepth 1 -maxdepth 1 ! -name 'test' ! -name '.*' -exec cp -R {} "$DST/" \;

# 图标：index.html / call-hud.html 引用 ../assets/icon.svg。
if [[ -f "$SRC_ICON" ]]; then
  cp "$SRC_ICON" "$DST/assets/icon.svg"
else
  echo "警告: 未找到 $SRC_ICON" >&2
fi

# 改写站外链接，避免自定义 scheme 下指向不存在的本地页面。
for html in "$DST"/*.html; do
  [[ -f "$html" ]] || continue
  sed -i.bak \
    -e 's#\.\./assets/icon\.svg#./assets/icon.svg#g' \
    -e 's#href="\.\./index\.html"#href="https://lengsukq.github.io/OpalDesk/" target="_blank"#g' \
    -e 's#href="\.\./overview\.html"#href="https://lengsukq.github.io/OpalDesk/overview.html" target="_blank"#g' \
    "$html"
  rm -f "$html.bak"
done

echo "前端已同步到 $DST"
