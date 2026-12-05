#!/bin/bash
set -e

# Usage: smoke-test.sh <包根目录>
# <包根目录>: 便携包解压后的 openresty-<版本>/ 目录
#
# 冒烟测试编排: 用包内 bin/openresty (便携 wrapper) 起多组不同配置的实例,
# 逐一做 HTTP 级断言。任何一组失败即退出非零 (发布门禁)。
#   默认 conf    → 包内自带 conf 原样启动 (验证 resty.core 经 $prefix 相对
#                  lua_package_path 加载 —— 便携化改动的核心点)
#   静态实例     → 首页 200 + 内容断言 + stub_status
#   Lua 实例     → content_by_lua 动态内容 (同时验证 LuaJIT 动态库加载)
#   TLS 实例     → 自签证书 https 200
#   代理实例     → ngx_http_proxy_connect_module 的 CONNECT 正向代理隧道
#   resty CLI    → bin/resty 按脚本位置定位 nginx (验证便携补丁)
#   flush 实例   → ngx.flush() 回归: 请求池不随 flush 次数增长、排队/同步 flush 字节完整、
#                  客户端暂不读取与中途断开、TLS (lua-nginx-module #2551 的下游补丁)

ROOT="${1:?Usage: $0 <包根目录>}"
ROOT="$(cd "$ROOT" && pwd)"
NGINX="$ROOT/bin/openresty"

log() { echo "==> $*"; }

[ -x "$NGINX" ] || { echo "错误: $NGINX 不存在或不可执行" >&2; exit 1; }

PY="$(command -v python3 || command -v python || true)"
if [ -z "$PY" ]; then
  PY="$(ls /opt/python/cp3*/bin/python3 2>/dev/null | head -1 || true)"
fi
# manylinux2014 的 PATH 上只有 python 2.7.5 (无 ssl.SSLContext), flush 回归的 TLS
# 慢客户端场景需要更新的 python: 优先选带 SSLContext 的解释器
if ! "$PY" -c 'import ssl; ssl.SSLContext' 2>/dev/null; then
  PY3="$(ls /opt/python/cp3*/bin/python3 2>/dev/null | head -1 || true)"
  [ -z "$PY3" ] || PY="$PY3"
fi
[ -n "$PY" ] || { echo "错误: 找不到 python, 无法探测端口" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "错误: 找不到 curl" >&2; exit 1; }

OPENSSL_BIN="${OPENSSL_BIN:-$(command -v openssl || true)}"
[ -n "$OPENSSL_BIN" ] || { echo "错误: 找不到 openssl 命令, 无法生成 TLS 测试证书" >&2; exit 1; }

P_DEF=8080; P_HTTP=12411; P_LUA=12412; P_TLS=12413; P_CONN=12414
P_FLUSH=12417; P_FLUSHQ=12418
WORK="$(mktemp -d /tmp/or-smoke.XXXXXX)"
# mktemp 创建的目录为 700, worker 默认以 nobody 运行会读不到 prefix 内文件
chmod 755 "$WORK"
PIDS=()
cleanup() {
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  # 默认 conf 场景是 daemon 模式, 经 pid 文件停止
  "$NGINX" -p "$ROOT/nginx/" -s quit >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

wait_port() {
  for _ in $(seq 1 50); do
    if "$PY" -c "import socket; socket.create_connection(('127.0.0.1', $1), 1).close()" 2>/dev/null; then
      return 0
    fi
    sleep 0.2
  done
  echo "错误: 端口 $1 的实例 10 秒内未就绪" >&2
  return 1
}

# make_prefix <名字>: 生成独立 prefix 目录 (conf/logs/html), 输出目录路径
make_prefix() {
  local d="$WORK/$1"
  mkdir -p "$d/conf" "$d/logs" "$d/html"
  echo "or-smoke-$1" > "$d/html/index.html"
  echo "$d"
}

# start_nginx <名字> <端口> [额外 server 配置...]: 写 conf 并以 wrapper 启动
# wrapper 按 -p 定位, conf 中相对路径 (html/logs) 均相对该 prefix;
# daemon off 保证 $! 即 master 进程, 便于清理
start_nginx() {
  local name="$1" port="$2"; shift 2
  local d; d="$(make_prefix "$name")"
  cat > "$d/conf/nginx.conf" <<EOF
daemon off;
worker_processes 1;
error_log logs/error.log warn;
pid logs/nginx.pid;
events { worker_connections 128; }
http {
  $LUA_PATH_CONF
  access_log off;
  server {
    listen 127.0.0.1:$port${LISTEN_EXTRA:-};
    $*
  }
}
EOF
  log "启动实例 $name (端口 $port)"
  "$NGINX" -p "$d/" > "$WORK/$name.out" 2>&1 &
  PIDS+=($!)
  if ! wait_port "$port"; then
    echo "----- 实例输出 ($WORK/$name.out) -----" >&2
    cat "$WORK/$name.out" >&2 || true
    echo "----- 错误日志 ($d/logs/error.log) -----" >&2
    cat "$d/logs/error.log" >&2 || true
    return 1
  fi
  LAST_PREFIX="$d"
}

# http_get <url> [curl 参数...]: 断言 200 并输出 body
http_get() {
  local url="$1"; shift
  curl -sf "$@" "$url"
}

# slow_client <端口> <路径> [tls]: 发出请求后停 0.5s 不读 (接收缓冲设得很小), 再读完
# 全部响应; 输出其中的数据字节数 ('Z' 的个数)。python 2/3 均可。
slow_client() {
  "$PY" - "$1" "$2" "${3:-}" <<'PYEOF'
import socket, ssl, sys, time

port, path, tls = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
s.settimeout(30)
s.connect(("127.0.0.1", port))
if tls:
    try:
        ctx = ssl.create_default_context()
    except AttributeError:
        ctx = ssl.SSLContext(ssl.PROTOCOL_SSLv23)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    s = ctx.wrap_socket(s)
s.sendall(("GET %s HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
           % path).encode())
time.sleep(0.5)
data = bytearray()
while True:
    try:
        buf = s.recv(65536)
    except socket.timeout:
        break
    if not buf:
        break
    data += buf
s.close()
print(data.count(b"Z"))
PYEOF
}

# 自定义 conf 的 Lua 搜索路径: 显式指向包内 (验证动态库/lua 库本身,
# 不依赖默认 conf 的注入)
LUA_PATH_CONF="lua_package_path \"$ROOT/lualib/?.lua;$ROOT/site/lualib/?.lua;;\";
  lua_package_cpath \"$ROOT/lualib/?.so;$ROOT/luajit/lib/?.so;;\";"

log "版本检查"
"$NGINX" -V 2>&1 | tail -1

# ---------- 默认 conf 实例: 包内 conf 原样启动 ----------
# 验证点: (1) 编译期绝对 prefix 无效时 conf/可定位 (wrapper -p);
# (2) 注入的 $prefix 相对 lua_package_path 能加载 resty.core (ngx_lua http
# 初始化阶段必需, 加载失败则 worker 无法服务)
# 默认 conf 监听 8080 (非特权端口); 若构建机上 8080 已被占用, 复制默认 conf
# 仅改监听端口, 以 -c 指定 (-p 仍为包内 nginx/, prefix 与 lua_package_path 的
# $prefix 语义不变, 不影响 resty.core 加载验证)
DEF_CONF=""
if ! "$PY" -c "import socket; s=socket.socket(); s.bind(('127.0.0.1', $P_DEF)); s.close()" 2>/dev/null; then
  P_DEF=18080
  # 除改监听端口外, 还须把相对 include (如 mime.types) 重写为绝对路径:
  # -c 指定外部 conf 后 conf-prefix 随之变为该 conf 所在目录, 相对 include
  # 会解析到临时目录下而找不到文件
  sed -E \
    -e "s/^([[:space:]]*listen[[:space:]]+)8080;/\1$P_DEF;/" \
    -e "s|^([[:space:]]*include[[:space:]]+)([^/[:space:]][^;]*;)|\1$ROOT/nginx/conf/\2|" \
    "$ROOT/nginx/conf/nginx.conf" > "$WORK/nginx-def.conf"
  grep -qE "^[[:space:]]*listen[[:space:]]+$P_DEF;" "$WORK/nginx-def.conf" \
    || { echo "错误: 默认 conf 监听端口改写失败" >&2; exit 1; }
  DEF_CONF="-c $WORK/nginx-def.conf"
  log "8080 被占用, 默认 conf 以端口 $P_DEF 启动 (conf 其余原样)"
fi
log "冒烟: 默认 conf 启动 (resty.core 加载)"
rm -f "$ROOT/nginx/logs/error.log"
"$NGINX" -p "$ROOT/nginx/" $DEF_CONF
if ! wait_port "$P_DEF"; then
  echo "----- 错误日志 ($ROOT/nginx/logs/error.log) -----" >&2
  cat "$ROOT/nginx/logs/error.log" >&2 || true
  exit 1
fi
body="$(http_get "http://127.0.0.1:$P_DEF/")"
[ -n "$body" ] || { echo "错误: 默认 conf 首页为空" >&2; exit 1; }
if grep -q "failed to load" "$ROOT/nginx/logs/error.log" 2>/dev/null; then
  echo "错误: 默认 conf 下 resty.core 等 lua 模块加载失败:" >&2
  cat "$ROOT/nginx/logs/error.log" >&2
  exit 1
fi
"$NGINX" -p "$ROOT/nginx/" -s quit
log "默认 conf 实例已正常退出"

# ---------- 默认 conf 的 cpath: 加载 lualib/ 下的 C 模块 (cjson) ----------
# 复制包内默认 conf, 只改监听端口并追加一个 server (不改 lua_package_* 行),
# 验证 cpath 能按 $prefix 相对路径从 lualib/ 加载 cjson。只测 resty.core
# 无法覆盖这一点: 装了 OpenResty 的机器上 ";;" 会兜底到编译期绝对路径而
# 掩盖缺陷。
P_CPATH=12415
P_CPATH_MAIN=12416
cat > "$WORK/cpath.conf" <<EOF
server {
    listen 127.0.0.1:$P_CPATH;
    location = /cjson {
        default_type text/plain;
        content_by_lua_block {
            local cjson = require "cjson"
            ngx.print(cjson.encode({ok = true}))
        }
    }
}
EOF
sed -E \
  -e "s/^([[:space:]]*listen[[:space:]]+)8080;/\1$P_CPATH_MAIN;/" \
  -e "s|^([[:space:]]*include[[:space:]]+)([^/[:space:]][^;]*;)|\1$ROOT/nginx/conf/\2|" \
  "$ROOT/nginx/conf/nginx.conf" > "$WORK/nginx-cpath.conf"
grep -qE "^[[:space:]]*listen[[:space:]]+$P_CPATH_MAIN;" "$WORK/nginx-cpath.conf" \
  || { echo "错误: cpath 测试 conf 监听端口改写失败" >&2; exit 1; }
# 在 http 块开头插入 include (awk 的 a\ 语义在 BSD/GNU 下一致)
awk -v inc="$WORK/cpath.conf" '
  /^http \{/ && !done { print; printf "    include %s;\n", inc; done=1; next }
  { print }' "$WORK/nginx-cpath.conf" > "$WORK/nginx-cpath.conf.new" \
  && mv "$WORK/nginx-cpath.conf.new" "$WORK/nginx-cpath.conf"
log "冒烟: 默认 conf 的 lua_package_cpath (cjson)"
rm -f "$ROOT/nginx/logs/error.log"
"$NGINX" -p "$ROOT/nginx/" -c "$WORK/nginx-cpath.conf"
if ! wait_port "$P_CPATH"; then
  echo "----- 错误日志 ($ROOT/nginx/logs/error.log) -----" >&2
  cat "$ROOT/nginx/logs/error.log" >&2 || true
  exit 1
fi
body="$(http_get "http://127.0.0.1:$P_CPATH/cjson")"
[ "$body" = '{"ok":true}' ] || { echo "错误: 默认 conf 下 cjson 不可用: $body" >&2; exit 1; }
"$NGINX" -p "$ROOT/nginx/" -s quit
log "默认 conf cpath 验证通过"

# ---------- 静态实例: 首页 + stub_status ----------
start_nginx static "$P_HTTP" 'location / { root html; }
    location = /status { stub_status; }'
log "冒烟: 静态首页 + stub_status"
body="$(http_get "http://127.0.0.1:$P_HTTP/")"
[ "$body" = "or-smoke-static" ] || { echo "错误: 静态首页内容不符: $body" >&2; exit 1; }
http_get "http://127.0.0.1:$P_HTTP/status" | grep -q 'Active connections:' \
  || { echo "错误: stub_status 输出异常" >&2; exit 1; }

# ---------- Lua 实例: content_by_lua (验证 LuaJIT 动态库 + lualib C 模块) ----------
start_nginx lua "$P_LUA" 'default_type text/plain;
    location = /hello { content_by_lua_block { ngx.print("hello-lua-" .. 21 * 2) } }
    location = /cjson { content_by_lua_block { local cjson = require "cjson"; ngx.print(cjson.encode({ok = true})) } }'
log "冒烟: Lua content_by_lua + cjson"
body="$(http_get "http://127.0.0.1:$P_LUA/hello")"
[ "$body" = "hello-lua-42" ] || { echo "错误: Lua 输出不符: $body" >&2; exit 1; }
body="$(http_get "http://127.0.0.1:$P_LUA/cjson")"
[ "$body" = '{"ok":true}' ] || { echo "错误: lualib 下 cjson 不可用: $body" >&2; exit 1; }

# ---------- ngx.flush() 回归用 location (TLS 实例与下方 flush 实例共用) ----------
# 覆盖 lua-nginx-module #2551 的下游补丁 (flush buf 每请求只分配一次):
#   /flush/leak    单请求内 n 次 ngx.flush(), 输出 worker RSS 增量 (KiB, 仅 Linux)
#   /flush/stream  每块 4 KiB 'Z' 后 flush; forever=1 时持续到 flush 失败
FLUSH_ROUNDS=256; FLUSH_CHUNK=4096; FLUSH_BYTES=$((FLUSH_ROUNDS * FLUSH_CHUNK))
# FLUSH_N 可用环境变量覆盖 (仅用于本地快速试跑; 发布构建保持默认值)
FLUSH_N="${FLUSH_N:-200000}"
cat > "$WORK/flush-locations.conf" <<'EOF'
default_type text/plain;

location = /flush/leak {
    content_by_lua_block {
        local f = io.open("/proc/self/status")
        if not f then
            ngx.say("leak check unavailable")
            return
        end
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
        local n = tonumber(ngx.var.arg_n) or 200000
        local wait = ngx.var.arg_wait == "1"
        ngx.print("x")
        ngx.flush(true)
        local before = rss_kib()
        for _ = 1, n do
            -- 空转 flush 不应失败; 失败说明 flush 没有真正执行 (如被缓冲模式吞掉)
            local ok, err = ngx.flush(wait)
            if not ok then
                ngx.say("flush-failed: ", err)
                return
            end
        end
        ngx.say(string.format("flushes=%d wait=%s rss_grew_kib=%d",
                              n, tostring(wait), rss_kib() - before))
    }
}

location = /flush/stream {
    content_by_lua_block {
        local wait = ngx.var.arg_wait == "1"
        local chunk = string.rep("Z", 4096)
        local rounds = 256
        if ngx.var.arg_forever == "1" then
            rounds = math.huge
        end
        for _ = 1, rounds do
            ngx.print(chunk)
            local ok, err = ngx.flush(wait)
            if not ok then
                ngx.log(ngx.WARN, "flush stream ended by: ", err)
                return
            end
        end
    }
}
EOF

# ---------- TLS 实例 ----------
TLSDIR="$WORK/tls"
mkdir -p "$TLSDIR"
MSYS2_ARG_CONV_EXCL='/CN=localhost' \
"$OPENSSL_BIN" req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "$TLSDIR/key.pem" -out "$TLSDIR/cert.pem" \
  -subj "/CN=localhost" >/dev/null 2>&1
# listen 行需要 ssl 参数 (LISTEN_EXTRA 由 start_nginx 拼接); sndbuf 调小使 ngx.flush()
# 回归的"客户端暂不读取"场景下输出在 nginx 内排队
LISTEN_EXTRA=" ssl sndbuf=32k"
start_nginx tls "$P_TLS" 'ssl_certificate '"$TLSDIR"'/cert.pem;
    ssl_certificate_key '"$TLSDIR"'/key.pem;
    location / { root html; }
    include '"$WORK"'/flush-locations.conf;'
unset LISTEN_EXTRA
TLS_PREFIX="$LAST_PREFIX"
log "冒烟: TLS"
body="$(http_get "https://127.0.0.1:$P_TLS/" -k)"
[ "$body" = "or-smoke-tls" ] || { echo "错误: TLS 首页内容不符: $body" >&2; exit 1; }

# ---------- CONNECT 正向代理实例 ----------
# proxy_connect 模块的 CONNECT 隧道: 用 curl --proxytunnel 强制 CONNECT 方式
# 经代理访问静态实例, 断言穿透后内容一致
NS="$(awk '/^nameserver/{print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
[ -n "$NS" ] || NS="8.8.8.8"
start_nginx conn "$P_CONN" 'resolver '"$NS"';
    proxy_connect;
    proxy_connect_allow all;
    proxy_connect_connect_timeout 5s;'
log "冒烟: CONNECT 正向代理隧道"
body="$(http_get "http://127.0.0.1:$P_HTTP/" --proxytunnel -x "http://127.0.0.1:$P_CONN")"
[ "$body" = "or-smoke-static" ] || { echo "错误: CONNECT 隧道内容不符: $body" >&2; exit 1; }

# ---------- resty CLI ----------
# 验证便携补丁: resty 按自身位置定位 nginx, 并注入包内 lua 搜索路径
log "冒烟: resty CLI"
out="$("$ROOT/bin/resty" -e 'io.write("resty-ok")')"
[ "$out" = "resty-ok" ] || { echo "错误: resty CLI 输出不符: $out" >&2; exit 1; }

# ---------- ngx.flush() 回归 (lua-nginx-module #2551 的下游补丁) ----------
# 发布门禁, 与补丁应用脚本的形态判定相互独立: 即使补丁被误判跳过, 请求池的线性
# 增长也会在这里被拦住。断言:
#   (1) 单请求内 200000 次 ngx.flush() 不使请求池线性增长 (worker RSS 口径, 仅
#       Linux; 修复前约增长 16000 KiB)
#   (2) 同步 flush (ngx.flush(true)) 的响应字节完整
#   (3) 客户端暂不读取时输出在 nginx 内排队 (多条 flush chain link 同时指向同一
#       flush buf), 客户端恢复读取后字节完整 —— 调小监听 socket 的发送缓冲 (sndbuf) 强制排队
#   (4) 客户端中途断开: 处理函数收到 flush 失败并正常退出, 错误日志无
#       zero size buf / alert / crit / error
# (2)~(4) 在 TLS 上重复; 非 Linux 平台跳过 (1)。
start_nginx flush "$P_FLUSH" "include $WORK/flush-locations.conf;"
FLUSH_PREFIX="$LAST_PREFIX"
LISTEN_EXTRA=" sndbuf=32k"
start_nginx flushq "$P_FLUSHQ" "include $WORK/flush-locations.conf;"
unset LISTEN_EXTRA
FLUSHQ_PREFIX="$LAST_PREFIX"

flush_fail() { echo "错误: ngx.flush() 回归: $*" >&2; exit 1; }
# flush_bytes_ok <文件> <说明>: 断言只含 FLUSH_BYTES 个 'Z'
flush_bytes_ok() {
  local n
  n="$(tr -d 'Z' < "$1" | wc -c | tr -d ' ')"
  [ "$n" = "0" ] || flush_fail "$2 含 $n 个非数据字节"
  n="$(wc -c < "$1" | tr -d ' ')"
  [ "$n" = "$FLUSH_BYTES" ] || flush_fail "$2 长度 $n, 期望 $FLUSH_BYTES"
}
# flush_log_ok <实例前缀> <说明>: 错误日志不得出现 zero size buf / alert / crit / error
flush_log_ok() {
  local bad
  bad="$(grep -E 'zero size buf|\[(alert|crit|error)\]' "$1/logs/error.log" || true)"
  [ -z "$bad" ] || { echo "错误: $2 的错误日志出现异常:" >&2; echo "$bad" >&2; exit 1; }
}

log "冒烟: ngx.flush() 回归 (请求池增长 / 字节完整 / 排队 / 客户端断开 / TLS)"
if [ -r /proc/self/status ]; then
  for wait in 0 1; do
    out="$(http_get "http://127.0.0.1:$P_FLUSH/flush/leak?n=$FLUSH_N&wait=$wait")"
    case "$out" in
      *flush-failed:*) flush_fail "ngx.flush(wait=$wait) 不可用 (门禁未生效): $out" ;;
    esac
    grew="$(printf '%s' "$out" | sed -n 's/.*rss_grew_kib=\([0-9][0-9]*\).*/\1/p')"
    [ -n "$grew" ] || flush_fail "泄漏检查无结果: $out"
    [ "$grew" -lt $((FLUSH_N * 32 / 1024)) ] \
      || flush_fail "$FLUSH_N 次 ngx.flush(wait=$wait) 使 worker RSS 增长 ${grew} KiB"
    log "  ngx.flush(wait=$wait) x $FLUSH_N: worker RSS 增长 ${grew} KiB"
  done
else
  log "  (非 Linux, 跳过请求池增长检查)"
fi

http_get "http://127.0.0.1:$P_FLUSH/flush/stream?wait=1" > "$WORK/flush-sync.txt"
flush_bytes_ok "$WORK/flush-sync.txt" "同步 flush 响应"
http_get "https://127.0.0.1:$P_TLS/flush/stream?wait=1" -k > "$WORK/flush-sync-tls.txt"
flush_bytes_ok "$WORK/flush-sync-tls.txt" "TLS 同步 flush 响应"
log "  同步 flush 字节完整 (明文与 TLS)"

got="$(slow_client "$P_FLUSHQ" "/flush/stream?wait=0")"
[ "$got" = "$FLUSH_BYTES" ] \
  || flush_fail "客户端暂不读取后收到 $got 字节, 期望 $FLUSH_BYTES"
if "$PY" -c 'import ssl; ssl.SSLContext' 2>/dev/null; then
  got="$(slow_client "$P_TLS" "/flush/stream?wait=0" tls)"
  [ "$got" = "$FLUSH_BYTES" ] \
    || flush_fail "TLS 客户端暂不读取后收到 $got 字节, 期望 $FLUSH_BYTES"
  log "  排队 flush 字节完整 (明文与 TLS)"
else
  log "  排队 flush 字节完整 (明文; python 无 ssl.SSLContext, 跳过 TLS)"
fi

# forever=1 的流一直输出到 flush 失败; curl --max-time 1 到时断开连接
curl -s --max-time 1 -o /dev/null \
  "http://127.0.0.1:$P_FLUSH/flush/stream?wait=1&forever=1" || true
curl -sk --max-time 1 -o /dev/null \
  "https://127.0.0.1:$P_TLS/flush/stream?wait=1&forever=1" || true
sleep 0.3
for pair in "flush:$FLUSH_PREFIX" "tls:$TLS_PREFIX"; do
  grep -Eq 'flush stream ended by: (client aborted|nginx output filter error)' \
    "${pair#*:}/logs/error.log" \
    || flush_fail "${pair%%:*} 实例在客户端断开后未记录 flush 失败"
  flush_log_ok "${pair#*:}" "${pair%%:*} 实例"
done
flush_log_ok "$FLUSHQ_PREFIX" "flushq 实例"
log "  客户端中途断开后处理函数正常退出, 错误日志无异常 (明文与 TLS)"

log "冒烟测试全部通过"
