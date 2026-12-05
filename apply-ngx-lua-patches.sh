#!/bin/bash
# 对 OpenResty 源码树里内置的 ngx_lua (configure 产物 build/ngx_lua-*/) 应用仓库维护的
# 下游补丁。Linux / macOS / Windows(MSYS2) 三个构建脚本共用, 在 ./configure 之后、
# make 之前调用。
#
# 用法: apply-ngx-lua-patches.sh <OpenResty 源码根目录>
#       OR_VERSION=<上游 OpenResty 版本> DIST_VERSION=<发行版本> (均可选)
#
# 补丁是否适用按 ngx_lua 源码的实际形态判断, 不按版本号:
#   受影响形态    → 应用 (只允许行号偏移, 不做模糊匹配), 并校验应用结果
#   已修复形态    → 跳过 (上游已自带修复, 应移除仓库补丁)
#   未受影响形态  → 跳过 (早于问题引入的版本)
#   其他 / 不匹配 → 中止构建, 需人工核对
#
# 每个补丁向 stdout 输出一行 "applied|..." 或 "skipped|..." 摘要; 若设置了
# NGX_LUA_PATCH_SUMMARY 文件, 同时追加到该文件 (构建脚本把 applied 行写进包内 README)。
#
# 应用了下游补丁的产物不是 OpenResty 官方原版: 给出 OR_VERSION 时, DIST_VERSION
# (缺省同上游版本) 必须与之不同, 否则中止构建, 避免与官方/既往发行同名不同内容。
#
# 补丁清单与移除条件见 patches/README.md:
#   ngx_lua-flush-buf.patch  ngx.flush() 的 flush buf 每请求一份
#                            (lua-nginx-module #2551)
set -e

ROOT="${1:?用法: apply-ngx-lua-patches.sh <OpenResty 源码根目录>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCHES_DIR="$SCRIPT_DIR/patches"
SUMMARY="${NGX_LUA_PATCH_SUMMARY:-}"
OR_VERSION="${OR_VERSION:-}"
DIST_VERSION="${DIST_VERSION:-$OR_VERSION}"

log() { echo "==> $*"; }
die() { echo "错误: $*" >&2; exit 1; }

# require_dist_version <补丁名称>: 该补丁即将应用, 发行版本不得等于上游版本
require_dist_version() {
    if [ -n "$OR_VERSION" ] && [ "$DIST_VERSION" = "$OR_VERSION" ]; then
        die "将应用下游补丁 $1: 产物不是 OpenResty $OR_VERSION 官方原版, 发行版本不得与上游版本相同; 请设置 DIST_VERSION (如 ${OR_VERSION}.post1)"
    fi
}

record() {  # record <applied|skipped> <名称> <补丁文件|-> <sha256|-> <说明>
    local line="$1|$2|$3|$4|$5"
    echo "$line"
    if [ -n "$SUMMARY" ]; then
        echo "$line" >> "$SUMMARY"
    fi
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# ---------- 定位 configure 解出的 ngx_lua 源码目录 ----------
NGX_LUA_DIR=""
for d in "$ROOT"/build/ngx_lua-*; do
    [ -d "$d/src" ] || continue
    [ -z "$NGX_LUA_DIR" ] || die "build/ 下有多个 ngx_lua-* 目录, 无法确定补丁目标"
    NGX_LUA_DIR="$d"
done
[ -n "$NGX_LUA_DIR" ] || die "未找到 build/ngx_lua-*/src (需先运行 ./configure)"

UTIL_H="$NGX_LUA_DIR/src/ngx_http_lua_util.h"
COMMON_H="$NGX_LUA_DIR/src/ngx_http_lua_common.h"
NGX_LUA_VER="${NGX_LUA_DIR##*/ngx_lua-}"
log "检查 ngx_lua 下游补丁 (build/ngx_lua-$NGX_LUA_VER)"

# ngx_http_lua_get_flush_chain() 的函数体: 签名行起, 到首个顶格 '}' 止
flush_chain_func() {
    sed -n '/^ngx_http_lua_get_flush_chain(/,/^}$/p' "$1"
}

# ---------- ngx_lua flush buf 每请求一份 (lua-nginx-module #2551) ----------
# 自 #2518 起每次 ngx.flush() 都从 r->pool 新分配一个 ngx_buf_t (80 B), 请求结束才释放;
# 长连接流式响应按小块 flush 时 worker 内存随 flush 次数线性增长。补丁改为每请求分配
# 一次并缓存在 ctx->flush_buf, 所有 flush chain link 共享; 不带 tag、不进入
# ctx->free_bufs, #2518 修复的"flush buf 仍在队列里就被回收"不会复现。
# 上游修复落地并进入 OpenResty 发布包后移除本补丁 (形态判定会自动报告"已修复")。
PATCH="$PATCHES_DIR/ngx_lua-flush-buf.patch"
NAME="ngx_lua-flush-buf"
FUNC="$(flush_chain_func "$UTIL_H")"
[ -n "$FUNC" ] || die "未在 $UTIL_H 中找到 ngx_http_lua_get_flush_chain(), 需人工核对 $NAME"
if printf '%s\n' "$FUNC" | grep -q 'flush_buf'; then
    log "跳过 $NAME: ngx_lua $NGX_LUA_VER 已含 flush buf 每请求一份的修复, 应移除仓库补丁"
    record skipped "$NAME" - - "already fixed in ngx_lua $NGX_LUA_VER"
elif printf '%s\n' "$FUNC" | grep -q 'ngx_http_lua_chain_get_free_buf'; then
    log "跳过 $NAME: ngx_lua $NGX_LUA_VER 早于 lua-nginx-module #2518, 不存在按次分配"
    record skipped "$NAME" - - "not affected (ngx_lua $NGX_LUA_VER predates #2518)"
elif printf '%s\n' "$FUNC" | grep -q 'ngx_calloc_buf(r->pool)'; then
    patch -d "$NGX_LUA_DIR" -p1 -F 0 --dry-run < "$PATCH" >/dev/null 2>&1 \
        || die "ngx_lua $NGX_LUA_VER 的 flush chain 实现与预期不符, $NAME 无法干净应用, 需人工核对"
    require_dist_version "$NAME"
    patch -d "$NGX_LUA_DIR" -p1 -F 0 --no-backup-if-mismatch < "$PATCH" >/dev/null 2>&1 \
        || die "应用 $NAME 失败"
    rm -f "$UTIL_H.orig" "$COMMON_H.orig"
    { grep -q 'ctx->flush_buf' "$UTIL_H" && grep -q '\*flush_buf;' "$COMMON_H"; } \
        || die "应用 $NAME 后的源码校验失败"
    log "已应用 $NAME (ngx_lua $NGX_LUA_VER, sha256 $(sha256_of "$PATCH"))"
    record applied "$NAME" "$PATCH" "$(sha256_of "$PATCH")" "ngx_lua $NGX_LUA_VER"
else
    die "无法识别 ngx_lua $NGX_LUA_VER 的 ngx_http_lua_get_flush_chain() 实现, 需人工核对 $NAME"
fi
