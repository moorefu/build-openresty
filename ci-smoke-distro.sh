#!/bin/bash
set -euo pipefail

# Usage: ci-smoke-distro.sh <包根目录>
# 在目标发行版容器内以 root 运行 (CI 的 smoke-distros job 用), 只依赖
# bash/coreutils/grep/sed, 不要求 perl/curl/python/openssl。
#
# 覆盖三个问题 (前两个曾经只在 Debian/Ubuntu + root 下暴露):
#   1) 编译期默认 user/group 为 nobody:nobody, 而 Debian 系只有 nogroup:
#      wrapper 必须自动探测并合并 user 指令 (含 -g 'daemon off;' 的调用姿势)
#   2) 默认 conf 的 lua_package_cpath 必须包含包内 lualib/, 否则 cjson 等
#      C 模块在干净容器里 require 失败 (";;" 兜底的编译期绝对路径不存在)
#   3) 单请求内大量 ngx.flush() 不得使请求内存线性增长 (lua-nginx-module #2551
#      的下游补丁): 本 job 的 centos:7 即真实 glibc 2.17 用户空间, 是发布产物在
#      目标 glibc 上运行该修复的直接证据

ROOT="${1:?Usage: $0 <包根目录>}"
ROOT="$(cd "$ROOT" && pwd)"
NGINX="$ROOT/bin/openresty"
PORT_HTTP=8080
PORT_CJSON=18080
FLUSH_N=100000
FLUSH_ROUNDS=64; FLUSH_CHUNK=4096
PID=""
WORK="$(mktemp -d /tmp/or-ci-smoke.XXXXXX)"

cleanup() {
  if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    kill "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  [ -f "$ROOT/nginx/logs/error.log" ] && cat "$ROOT/nginx/logs/error.log" >&2
  exit 1
}

[ -x "$NGINX" ] || fail "$NGINX 不存在或不可执行"

echo "==> [1/6] 默认 conf 语法检查 (root, 无 -g)"
"$NGINX" -t || fail "默认 conf 启动检查失败 (getgrnam?)"

echo "==> [2/6] 默认 conf + -g 'daemon off;' (容器 CMD 常见姿势)"
"$NGINX" -t -g 'daemon off;' || fail "-g 合并后启动检查失败"

echo "==> [3/6] 默认 conf 的 lua_package_cpath 含 lualib/"
grep -Fq 'lua_package_cpath "$prefix/../lualib/?.so;$prefix/../luajit/lib/?.so;;";' \
  "$ROOT/nginx/conf/nginx.conf" || fail "默认 conf 的 cpath 缺少 lualib/?.so"

echo "==> [4/6] 启动: 默认 conf + cjson / ngx.flush() location"
cat > "$ROOT/nginx/conf/ci-smoke.conf" <<'EOF'
server {
    listen 18080;
    location = /cjson {
        default_type text/plain;
        content_by_lua_block {
            local cjson = require "cjson"
            ngx.print("cjson-ok")
        }
    }

    # lua_http10_buffering off: 本脚本的客户端是 HTTP/1.0, 默认缓冲模式下 ngx.flush()
    # 是空操作 (直接返回 nil, "buffering"), 测不到任何东西。
    # 单请求内 100000 次 ngx.flush(), 输出 worker RSS 增量 (KiB); 任一次 flush 失败即显式报错
    location = /flush {
        lua_http10_buffering off;
        default_type text/plain;
        content_by_lua_block {
            local f = assert(io.open("/proc/self/status"))
            f:close()
            local function rss_kib()
                local fh = assert(io.open("/proc/self/status"))
                for line in fh:lines() do
                    local v = line:match("^VmRSS:%s+(%d+)")
                    if v then
                        fh:close()
                        return tonumber(v)
                    end
                end
                fh:close()
            end
            ngx.print("x")
            local ok, err = ngx.flush(true)
            if not ok then
                ngx.print("flush-failed: ", err)
                return
            end
            local before = rss_kib()
            for _ = 1, 100000 do
                local ok, err = ngx.flush(true)
                if not ok then
                    ngx.print("flush-failed: ", err)
                    return
                end
            end
            ngx.say(string.format("flush-ok-%d", rss_kib() - before))
        }
    }

    # 每块 4 KiB 'Z' 后 flush
    location = /flush/stream {
        lua_http10_buffering off;
        default_type text/plain;
        content_by_lua_block {
            local chunk = string.rep("Z", 4096)
            for _ = 1, 64 do
                ngx.print(chunk)
                ngx.flush(true)
            end
        }
    }
}
EOF
# include 的相对路径按主 conf 所在目录解析 (conf_prefix)
sed -i '/^http {/a\    include ci-smoke.conf;' "$ROOT/nginx/conf/nginx.conf"

"$NGINX" -g 'daemon off;' > "$WORK/nginx.out" 2>&1 &
PID=$!

ready=0
for _ in $(seq 1 50); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$PORT_CJSON") 2>/dev/null; then
    ready=1
    break
  fi
  kill -0 "$PID" 2>/dev/null || break
  sleep 0.2
done
[ "$ready" = 1 ] || { cat "$WORK/nginx.out" >&2; fail "端口 $PORT_CJSON 未就绪"; }

http_get() {
  local port="$1" path="$2"
  ( exec 3<>"/dev/tcp/127.0.0.1/$port" || exit 1
    printf 'GET %s HTTP/1.0\r\nHost: localhost\r\n\r\n' "$path" >&3
    cat <&3
  )
}

body="$(http_get "$PORT_CJSON" /cjson)"
case "$body" in
  *cjson-ok*) ;;
  *) fail "cjson 断言失败: $body" ;;
esac

head="$(http_get "$PORT_HTTP" /)"
case "$head" in
  *" 200 "*) ;;
  *) fail "默认 conf 首页未返回 200: $head" ;;
esac

echo "==> [5/6] ngx.flush() x $FLUSH_N: worker RSS 增量"
body="$(http_get "$PORT_CJSON" /flush)"
grew="$(printf '%s' "$body" | sed -n 's/.*flush-ok-\([0-9][0-9]*\).*/\1/p')"
case "$body" in
  *flush-ok-*) ;;
  *flush-failed:*) fail "ngx.flush() 不可用 (门禁未生效): $(printf '%s' "$body" | sed -n 's/.*\(flush-failed:[^<]*\).*/\1/p')" ;;
  *) fail "ngx.flush() 请求未正常返回: $body" ;;
esac
# 回归 (每次 flush 新分配一个 80 字节的 ngx_buf_t) 时约增长 8000 KiB
[ "$grew" -lt $((FLUSH_N * 32 / 1024)) ] \
  || fail "$FLUSH_N 次 ngx.flush() 使 worker RSS 增长 ${grew} KiB"

echo "==> [6/6] ngx.flush() 流字节完整 (glibc: $(getconf GNU_LIBC_VERSION 2>/dev/null || echo n/a))"
body="$(http_get "$PORT_CJSON" /flush/stream)"
n="$(printf '%s' "$body" | tr -cd 'Z' | wc -c)"
[ "$n" = "$((FLUSH_ROUNDS * FLUSH_CHUNK))" ] \
  || fail "ngx.flush() 流收到 $n 个数据字节, 期望 $((FLUSH_ROUNDS * FLUSH_CHUNK))"
if grep -Eq 'zero size buf|\[(alert|crit|error)\]' "$ROOT/nginx/logs/error.log" 2>/dev/null; then
  fail "错误日志出现异常: $(grep -E 'zero size buf|\[(alert|crit|error)\]' "$ROOT/nginx/logs/error.log" | head -3)"
fi

echo "PASS: 默认 conf + nobody/nogroup 自适应 + lualib cpath + ngx.flush() (RSS +${grew} KiB)"
