#!/usr/bin/env bash
# 把 iOS 工程与 Release 工作流安装到 OpalDesk fork 仓库，并生成一次提交。
# 用法: ./scripts/install-into-fork.sh /path/to/OpalDesk-fork
# 随后由你在有权限的环境执行: git push origin master
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FORK_ROOT="${1:-}"

if [[ -z "$FORK_ROOT" || ! -d "$FORK_ROOT/.git" ]]; then
  echo "用法: $0 /path/to/OpalDesk-fork" >&2
  exit 1
fi

DEST_IOS="$FORK_ROOT/ios/OpalCast-iOS"
DEST_WF="$FORK_ROOT/.github/workflows/ios-release.yml"

mkdir -p "$FORK_ROOT/ios" "$FORK_ROOT/.github/workflows"
rm -rf "$DEST_IOS"
cp -R "$PROJECT_DIR" "$DEST_IOS"
rm -rf "$DEST_IOS/.git"

# 把工作流放到仓库根（GitHub 只识别根目录的 .github/workflows）。
cp "$PROJECT_DIR/.github-workflows/ios-release.yml" "$DEST_WF"

cd "$FORK_ROOT"
git add ios/OpalCast-iOS .github/workflows/ios-release.yml
git -c user.name="${GIT_AUTHOR_NAME:-OpalCast CI}" \
    -c user.email="${GIT_AUTHOR_EMAIL:-opalcast@example.com}" \
    commit -m "feat(ios): add OpalCast iOS client and release workflow" || true

echo "已安装到 $FORK_ROOT"
echo "请确认 remote 指向你的 fork 后执行: git push origin HEAD"
