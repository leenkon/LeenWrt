#!/usr/bin/env bash
# sync-fwx.sh — 从 fanchmwrt 同步 fwx 组件与 fanchmwrt 系统主题到 LeenWrt（升级 fork 的 fwx / 主题）
# 用法: scripts/sync-fwx.sh [branch|pinned-SHA]   默认 fanchmwrt-25.12.4；传 40 位 commit SHA 则钉死模式(按该 SHA 拉取四组件, 不追分支头/不改写钉点/950, 供 CI 构建)
# 升级后请审阅 git diff，确认无误再提交推送。
# Windows python3 stdout 为 CRLF 而 mapfile 只去 \n，路径尾残留 \r 会让 curl 报 "URL rejected: Bad path"；
# 故所有 python3 输出管道统一 tr -d '\r'（Linux 下为 no-op）。
# mktemp 在 Windows 默认返回 C:\... 盘符路径，rm -rf 会被安全钩子拒绝，故统一指定 /tmp 模板。
set -euo pipefail

die() { echo "ERR: $*" >&2; exit 1; }
# GitHub raw / API 偶发 TLS 断连或大响应截断，统一重试；tree JSON 另有完整性校验
_curl() { curl -fsSL --retry 3 --retry-all-errors --retry-delay 1 "$@"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 复用 leenwrt.conf 的上游钉点作为单一来源（FWX_UPSTREAM_REPO / FWX_UPSTREAM_PATH / FWX_UPSTREAM_BRANCH）
# shellcheck disable=SC1090
source "$ROOT/cores/leenwrt.conf" 2>/dev/null || true
BRANCH="${1:-${FWX_UPSTREAM_BRANCH:-fanchmwrt-25.12.4}}"
SRC_PATH="${FWX_UPSTREAM_PATH:-package/fcm/fwx}"
FWX_REPO="${FWX_UPSTREAM_REPO:-fanchmwrt/fanchmwrt}"
# 钉死模式：若第一个参数是完整 commit SHA(40位hex)，按该 SHA 拉取四组件，不追分支头、
# 不改写 FWX_COMMIT/THEME_COMMIT/950（供 CI 构建，避免 DPI 补丁上下文不符被静默跳过）
PINNED=0
if [[ "$BRANCH" =~ ^[0-9a-f]{40}$ ]]; then
  PINNED=1
  echo "[sync-fwx] 钉死模式: 按 FWX_COMMIT=$BRANCH 拉取, 不追分支头"
fi
RAW="https://raw.githubusercontent.com/$FWX_REPO/$BRANCH"
API="https://api.github.com/repos/$FWX_REPO/git/trees/$BRANCH?recursive=1"
LOCAL_FWX="$ROOT/feeds/fwx/fwx"
FWX_PATCH_DIR="$ROOT/patches/fwx"
TREE_JSON="$(mktemp /tmp/leenfwx-tree.XXXXXX)"
trap 'rm -rf "${TMPFX:-}" "${TMP_THEME:-}" "$TREE_JSON" 2>/dev/null' EXIT

echo "== sync-fwx: 从 fanchmwrt@$BRANCH 同步 fwx 组件 =="

# tree API 响应约 3MB，代理偶发截断会让 json.load 读到半截数据；一次拉取并校验后复用，
# 避免四组件各自请求（5 次大响应）且解析失败时静默沿用旧源码。
TREE_OK=0
for i in 1 2 3; do
  if _curl "$API" -o "$TREE_JSON" && python3 -c "import json,sys;assert isinstance(json.load(sys.stdin).get('tree'),list)" < "$TREE_JSON" >/dev/null 2>&1; then
    TREE_OK=1; break
  fi
  echo "[sync-fwx] tree 数据不完整，第 $i 次重试" >&2
  sleep 1
done
[ "$TREE_OK" = "1" ] || die "GitHub tree API 连续 3 次返回不完整 JSON"

# 从缓存的 tree 取指定前缀下的 blob 路径；extra 为附加 Python 条件（如 and 'fwx' in p）
_tree_paths() {
  local prefix="$1" extra="${2:-}"
  python3 -c "
import sys,json
for t in json.load(sys.stdin).get('tree',[]):
    p=t['path']
    if t['type']=='blob' and p.startswith('$prefix/') $extra:
        print(p)
" < "$TREE_JSON" | tr -d '\r'
}

# 通用组件同步：package/fcm/<name> -> feeds/fwx/<name>
# fwxd / libfwx_common 均为 luci-app-fwx-* 必需依赖，缺一不可；空列表必须 fail-fast，否则 CI 会沿用旧源码继续构建
_sync_component() {
  local name="$1"
  local src="package/fcm/$name"
  local local_dir="$ROOT/feeds/fwx/$name"
  local tmp
  local -a cf
  tmp="$(mktemp -d /tmp/leenfwx-component.XXXXXX)"
  mapfile -t cf < <(_tree_paths "$src")
  [ "${#cf[@]}" -gt 0 ] || die "未拉取到组件 $name 源文件"
  for f in "${cf[@]}"; do
    rel="${f#$src/}"; dst="$tmp/$rel"
    mkdir -p "$(dirname "$dst")"
    _curl "$RAW/$f" -o "$dst"
  done
  rm -rf "$local_dir"; mkdir -p "$local_dir"; cp -a "$tmp/." "$local_dir/"
  echo "已刷新 feeds/fwx/$name/ (${#cf[@]} 文件)"
  rm -rf "$tmp"
}

# 1) 取版本锚点（commit + date）
read -r SHA DATE < <(_curl "https://api.github.com/repos/$FWX_REPO/commits?sha=$BRANCH&per_page=1" \
  | python3 -c "import sys,json;d=json.load(sys.stdin)[0];print(d['sha'], d['commit']['committer']['date'][:10])" | tr -d '\r')
echo "源 commit: $SHA ($DATE)"

# 2) 列出 fwx 源文件（递归 tree，仅 blob，路径前缀 package/fcm/fwx/）
mapfile -t FILES < <(_tree_paths "$SRC_PATH")
echo "发现 ${#FILES[@]} 个 fwx 源文件"
[ "${#FILES[@]}" -gt 0 ] || die "未拉取到 fwx 源文件，请检查分支 $BRANCH"

# 3) 先下载到临时区，成功后再替换本地（避免网络失败破坏工作树）
TMPFX="$(mktemp -d /tmp/leenfwx-fwx.XXXXXX)"
for f in "${FILES[@]}"; do
  rel="${f#$SRC_PATH/}"
  dst="$TMPFX/$rel"
  mkdir -p "$(dirname "$dst")"
  _curl "$RAW/$f" -o "$dst"
done
rm -rf "$LOCAL_FWX"
mkdir -p "$LOCAL_FWX"
cp -a "$TMPFX/." "$LOCAL_FWX/"
echo "已刷新 feeds/fwx/fwx/ (${#FILES[@]} 文件)"

# 3b) 同步 fanchmwrt 系统主题（与 fwx 核心同源 package/fcm，仅路径不同：package/fcm/luci-theme-fanchmwrt）
THEME_SRC_PATH="${THEME_UPSTREAM_PATH:-package/fcm/luci-theme-fanchmwrt}"
LOCAL_THEME="$ROOT/feeds/fwx/luci-theme-fanchmwrt"
mapfile -t THEME_FILES < <(_tree_paths "$THEME_SRC_PATH")
echo "发现 ${#THEME_FILES[@]} 个主题源文件"
[ "${#THEME_FILES[@]}" -gt 0 ] || die "未拉取到主题源文件"
TMP_THEME="$(mktemp -d /tmp/leenfwx-theme.XXXXXX)"
for f in "${THEME_FILES[@]}"; do
  rel="${f#$THEME_SRC_PATH/}"
  dst="$TMP_THEME/$rel"
  mkdir -p "$(dirname "$dst")"
  _curl "$RAW/$f" -o "$dst"
done
rm -rf "$LOCAL_THEME"
mkdir -p "$LOCAL_THEME"
cp -a "$TMP_THEME/." "$LOCAL_THEME/"
echo "已刷新 feeds/fwx/luci-theme-fanchmwrt/ (${#THEME_FILES[@]} 文件)"

# 3c) 同步其余 fwx 核心组件（fwxd + libfwx_common）
_sync_component fwxd
_sync_component libfwx_common

# 4) 同步 950 内核补丁（hack-6.12 下含 fwx 的补丁）；钉死模式跳过，保留本地钉点补丁
if [ "$PINNED" != "1" ]; then
  mapfile -t KPATCHES < <(_tree_paths "target/linux/generic/hack-6.12" "and 'fwx' in p")
  [ "${#KPATCHES[@]}" -gt 0 ] || die "未找到 950 内核补丁（hack-6.12/*fwx*）"
  for kp in "${KPATCHES[@]}"; do
    _curl "$RAW/$kp" -o "$FWX_PATCH_DIR/$(basename "$kp")"
    echo "  已更新补丁 $(basename "$kp")"
  done
fi

# 5) 刷新 cores/leenwrt.conf 的 FWX_COMMIT / THEME_COMMIT（钉死模式跳过，保持钉点单一来源）
CONF="$ROOT/cores/leenwrt.conf"
if [ "$PINNED" != "1" ] && [ -f "$CONF" ]; then
  sed -i -E "s#^FWX_COMMIT=.*#FWX_COMMIT=\"$SHA\"#" "$CONF"
  sed -i -E "s#^THEME_COMMIT=.*#THEME_COMMIT=\"$SHA\"#" "$CONF"
  echo "已刷新 cores/leenwrt.conf FWX_COMMIT / THEME_COMMIT -> $SHA"
fi

# 升级模式：校验 DPI bounds 补丁对新源码 clean apply 且无 fuzz，否则阻断（防静默产出 panic 固件）
if [ "$PINNED" != "1" ] && [ -f "$FWX_PATCH_DIR/fwx-match-feature-crash.patch" ]; then
  DRY_OUT="$(patch -p1 --dry-run -d "$LOCAL_FWX" < "$FWX_PATCH_DIR/fwx-match-feature-crash.patch" 2>&1)" \
    || die "fwx-match-feature-crash.patch 无法应用到升级后的 fwx 源码，请同步更新补丁或重新钉 FWX_COMMIT: $DRY_OUT"
  case "$DRY_OUT" in
    *[Ff][Uu][Zz][Zz]*) die "fwx DPI 补丁 fuzz 命中，拒绝升级: $DRY_OUT" ;;
  esac
fi
echo "== sync-fwx 完成。请审阅 git diff，确认无误后提交推送 =="
