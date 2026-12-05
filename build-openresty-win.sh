#!/bin/bash
set -e

# Usage: ./build-openresty-win.sh <version> [arch]
# Run inside MSYS2 MINGW64/MINGW32 shell
# DIST_VERSION env: release version used in the artifact file name (defaults to
# <version>); a release carrying downstream patches must use a new, unambiguous one.
#
# Delegates to OpenResty's own util/build-win32.sh and util/package-win32.sh
# for a build process that matches upstream's tested Windows configuration.
#
# Downstream source patches for the bundled ngx_lua are applied by the shared
# apply-ngx-lua-patches.sh (same logic as the Linux/macOS builds).
#
# CI Windows runner 上 MinGW gcc 偶发编译挂死(单个 gcc 调用中途永久停止
# 输出, 本地无法复现), 因此构建主体包了输出停滞看门狗 + 整体重试:
#   - run_with_watchdog: 后台跑命令, 日志停滞 >6 分钟即 taskkill 整个
#     进程树并按失败处理(增量回显日志保持 CI 可观测)
#   - 依赖源码包下载带 gzip 完整性校验与重试, 避免半截包被后续尝试复用
#   - 失败自动清理源码树从头重试, 最多 3 次
# 打包后自动做解包冒烟(静态 + Lua + ngx.flush, 验证 nginx.exe/LuaJIT 可用)。

VERSION="${1:?Usage: $0 <version> [arch]}"
ARCH="${2:-x86_64}"

# ngx_http_proxy_connect_module 版本。
PROXY_CONNECT_VER="${PROXY_CONNECT_VER:-v0.0.7}"
# GitHub archive tarball 的顶层目录会去掉 tag 名前导的 v（v0.0.7 -> 0.0.7）
PROXY_CONNECT_DIR="ngx_http_proxy_connect_module-${PROXY_CONNECT_VER#v}"

# 本脚本所在目录（patches/ 存放 nginx 1.31+ 的适配补丁、resty 便携补丁与 ngx_lua 下游补丁）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 发行版本: 只用于产物文件名 (与 CI 的 tag 一致), 默认与 OpenResty 版本相同。
# 带下游补丁的发行必须给出新的、不可混淆的版本号; 包内目录仍用上游 $VERSION。
DIST_VERSION="${DIST_VERSION:-$VERSION}"

# 下游源码补丁的应用结果 (apply-ngx-lua-patches.sh 写入, 打包时写进包内 README.txt)。
# win-patch-apply.sh 与本脚本在同一 MSYS2 bash 环境运行, /tmp 路径直接沿用。
PATCH_SUMMARY="$(mktemp /tmp/.or-patch-summary.XXXXXX)"

# 包内 README 的下游补丁清单: 只列实际应用的补丁
patch_readme() {
  local n=0 st name file sha note
  while IFS='|' read -r st name file sha note; do
    [ "$st" = "applied" ] || continue
    echo "  - patches/$name.patch (sha256 $sha; 应用于 $note)"
    n=$((n + 1))
  done < "$PATCH_SUMMARY"
  [ "$n" -gt 0 ] || echo "  (无: 所构建的 OpenResty 版本不需要下游补丁)"
}

# 补丁选择（与 build-openresty.sh 相同）：
#   nginx >= 1.31（OpenResty 1.31.x+）：核心已内置 CONNECT 请求行解析，
#   需使用仓库 patches/ 下的适配补丁；
#   更早版本使用模块自带补丁（proxy_connect_rewrite_102101.patch）。
NGINX_VER="${VERSION%.*}"
if [ "$(printf '%s\n' "${NGINX_VER}" "1.31" | sort -V | head -1)" = "1.31" ]; then
    PROXY_CONNECT_PATCH="proxy_connect_1311.patch"
    PROXY_CONNECT_NEW_NGINX=1
else
    PROXY_CONNECT_PATCH="proxy_connect_rewrite_102101.patch"
    PROXY_CONNECT_NEW_NGINX=0
fi

# 上限 4: GitHub Windows runner 核数增大后 $(nproc) 高并发 MinGW gcc 会随机
# 挂死(编译单文件中途无输出), 限并发以稳定构建
JOBS_DEFAULT="$(nproc)"
[ "$JOBS_DEFAULT" -gt 4 ] && JOBS_DEFAULT=4
export JOBS="${JOBS:-$JOBS_DEFAULT}"

CACHE_DIR="${CACHE_DIR:-$(pwd)/cache}"
mkdir -p "$CACHE_DIR"

log() { echo "==> $*"; }

# 下载并校验 gzip 完整性: wget 中断会留下半截文件, 只判断文件是否存在
# 会把半截包当成"已下载", 后续 tar 解包必然失败。
download() {
  local url="$1"
  local out="${2:-$(basename "$url")}"
  local cache_file="$CACHE_DIR/$out"
  local i
  if [ -s "$cache_file" ] && gzip -t "$cache_file" 2>/dev/null; then
    echo "==> Cache hit: $cache_file"
    cp "$cache_file" "$out"
    return 0
  fi
  rm -f "$cache_file"
  for i in 1 2 3 4 5; do
    echo "==> Downloading $url (尝试 $i/5)"
    if wget -q --show-progress --tries=3 --timeout=60 --retry-connrefused \
        "$url" -O "$cache_file" && gzip -t "$cache_file" 2>/dev/null; then
      cp "$cache_file" "$out"
      return 0
    fi
    rm -f "$cache_file"
    [ "$i" -lt 5 ] && sleep 2
  done
  echo "ERROR: 下载失败或文件损坏: $url" >&2
  return 1
}

# Check prerequisites
for cmd in wget zip unzip unix2dos patch perl gcc make curl; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: $cmd is required"; exit 1; }
done

log "Building OpenResty ${VERSION} for Windows (MSYS2)"

# run_with_watchdog <停滞秒数> <命令...>
# 后台执行命令; 每 30s 检查日志增量回显; 日志大小停滞超过阈值视为挂死,
# taskkill 整个 Windows 进程树(挂死的 gcc 无法被 msys kill 单独杀死),
# 返回 124。命令正常退出则透传返回码。
run_with_watchdog() {
  local idle_secs="$1"; shift
  local wdlog="/tmp/or-wd-$$.$RANDOM.log"
  local last_size=0 last_emit=0 last_change
  rm -f "$wdlog"; touch "$wdlog"
  last_change=$(date +%s)
  "$@" > "$wdlog" 2>&1 &
  local pgid=$!
  while kill -0 "$pgid" 2>/dev/null; do
    sleep 30
    local sz winpid
    sz=$(stat -c %s "$wdlog" 2>/dev/null || echo 0)
    # 增量回显新日志, 保持 CI 实时可观测
    if [ "$sz" -gt "$last_emit" ]; then
      tail -c +"$((last_emit + 1))" "$wdlog"
      last_emit=$sz
    fi
    if [ "$sz" != "$last_size" ]; then
      last_size=$sz; last_change=$(date +%s)
    elif [ $(( $(date +%s) - last_change )) -gt "$idle_secs" ]; then
      echo "==> 看门狗: 日志停滞超过 ${idle_secs}s, 终止进程树 (msys pid $pgid)" >&2
      winpid="$(cat "/proc/$pgid/winpid" 2>/dev/null || echo "$pgid")"
      taskkill //T //F //PID "$winpid" >/dev/null 2>&1 || kill -9 "$pgid" 2>/dev/null || true
      sleep 2
      kill -0 "$pgid" 2>/dev/null && kill -9 "$pgid" 2>/dev/null || true
      if [ "$last_emit" -lt "$sz" ]; then tail -c +"$((last_emit + 1))" "$wdlog"; fi
      rm -f "$wdlog"
      return 124
    fi
  done
  local rc=0
  wait "$pgid" || rc=$?
  local sz2
  sz2=$(stat -c %s "$wdlog" 2>/dev/null || echo 0)
  if [ "$sz2" -gt "$last_emit" ]; then tail -c +"$((last_emit + 1))" "$wdlog"; fi
  rm -f "$wdlog"
  return $rc
}

# attempt_build: 解压源码 -> 平台适配 sed -> 注入模块 -> 看门狗内构建
# (失败由调用方清理重试; 从源码树外调用)
attempt_build() {
  rm -rf "openresty-${VERSION}"
  tar xzf "openresty-${VERSION}.tar.gz"
  cd "openresty-${VERSION}"

  # Fix 1: $OS returns 'cygwin' (not 'msys') under MSYS2 perl,
  # causing Windows-specific LuaJIT DLL installation to be skipped.
  sed -i "s/\\\$OS eq 'msys'/\\\$OS eq 'msys' || \\\$OS eq 'cygwin'/g" configure

  # Fix 2: 'cmd /c' triggers MSYS2 path translation (/c -> C:\),
  # popping up a visible cmd window. 'cmd //c' passes args literally.
  sed -i "s|cmd /c '|cmd //c '|g" util/package-win32.sh

  # Fix 3: Hardcoded /c/msys64/mingw32 doesn't match GitHub Actions
  # MSYS2 install path. Use the MSYS2 mount /mingw32 instead.
  sed -i "s#mingw32=/c/msys64/mingw32#mingw32=/mingw32#" util/package-win32.sh

  # Fix 4: zlib.net returns 415 for plain HTTP wget requests.
  # Use HTTPS instead.
  sed -i "s#http://zlib.net/#https://zlib.net/#" util/build-win32.sh

  # Fix 5: 集成 ngx_http_proxy_connect_module。
  # 1) 给 configure 注入 --add-module（绝对路径，避免相对路径在 build/ 内解析错误）；
  # 2) 在 make 之前调用 win-patch-apply.sh 给 nginx 核心、模块与内置 ngx_lua 打补丁。
  #    ngx_lua 下游补丁走三个平台共用的 apply-ngx-lua-patches.sh (此处的 cwd 是
  #    OpenResty 源码根目录, 与上游 util/build-win32.sh 执行 make 的位置一致)。
  if [ "${PROXY_CONNECT_NEW_NGINX}" = "1" ]; then
    cat > win-patch-apply.sh <<EOF
#!/bin/bash
set -e
NGINX_SRC="\$(pwd)/\$(find build -maxdepth 1 -type d -name 'nginx-*' | head -1)"
echo "==> Patching nginx core at \${NGINX_SRC} (${PROXY_CONNECT_PATCH})"
patch -d "\${NGINX_SRC}" -p1 < "${SCRIPT_DIR}/patches/${PROXY_CONNECT_PATCH}" || exit 1
echo "==> Patching proxy_connect module for nginx 1.31+"
patch -d "\$(pwd)/../${PROXY_CONNECT_DIR}" -p1 < "${SCRIPT_DIR}/patches/proxy_connect_module_1311.patch" || exit 1
NGX_LUA_PATCH_SUMMARY="${PATCH_SUMMARY}" OR_VERSION="${VERSION}" DIST_VERSION="${DIST_VERSION}" bash "${SCRIPT_DIR}/apply-ngx-lua-patches.sh" "\$(pwd)" || exit 1
EOF
  else
    cat > win-patch-apply.sh <<EOF
#!/bin/bash
set -e
NGINX_SRC="\$(pwd)/\$(find build -maxdepth 1 -type d -name 'nginx-*' | head -1)"
echo "==> Patching nginx core at \${NGINX_SRC} (${PROXY_CONNECT_PATCH})"
patch -d "\${NGINX_SRC}" -p1 < "\$(pwd)/../${PROXY_CONNECT_DIR}/patch/${PROXY_CONNECT_PATCH}" || exit 1
NGX_LUA_PATCH_SUMMARY="${PATCH_SUMMARY}" OR_VERSION="${VERSION}" DIST_VERSION="${DIST_VERSION}" bash "${SCRIPT_DIR}/apply-ngx-lua-patches.sh" "\$(pwd)" || exit 1
EOF
  fi
  chmod +x win-patch-apply.sh
  # configure 参数注入 --add-module（绝对路径，避免相对路径在 build/ 内解析错误）。
  # 匹配 --with-openssl=objs/lib/ 行（唯一），在其后追加 --add-module。
  ADDON_DIR="$(pwd)/../${PROXY_CONNECT_DIR}"
  export ADDON_DIR
  perl -i -pe 'if (/^    --with-openssl=objs\/lib\/\$OPENSSL/) {
      $_ .= "    --add-module=\"$ENV{ADDON_DIR}\" \x5c\n";
  }' util/build-win32.sh
  # make 之前调用补丁脚本（匹配 make -j$JOBS 行，唯一）
  perl -i -pe 'if (/^make -j\$JOBS/) {
      $_ = "bash win-patch-apply.sh || exit 1\n" . $_;
  }' util/build-win32.sh

  # 依赖预下载: 上游 util/build-win32.sh 只在文件不存在时下载, 而 wget
  # 中断会留下半截 tarball。半截文件一旦存在, 后续每次重试都会跳过下载,
  # 直接 tar 解包失败(CI 2026-11-16 的 x86 job 即此原因)。这里按上游
  # 声明的版本提前下载, 带 gzip 完整性校验与重试, 保证交给上游的是完整包。
  local dep_ssl dep_pcre dep_zlib
  dep_ssl="$(sed -n 's/^OPENSSL=//p' util/build-win32.sh | head -1)"
  dep_pcre="$(sed -n 's/^PCRE=//p' util/build-win32.sh | head -1)"
  dep_zlib="$(sed -n 's/^ZLIB=//p' util/build-win32.sh | head -1)"
  if [ -n "$dep_ssl" ] && [ -n "$dep_pcre" ] && [ -n "$dep_zlib" ]; then
    (
      cd .. &&
      download "https://github.com/openssl/openssl/releases/download/${dep_ssl}/${dep_ssl}.tar.gz" &&
      download "https://github.com/PCRE2Project/pcre2/releases/download/${dep_pcre}/${dep_pcre}.tar.gz" &&
      download "https://github.com/madler/zlib/releases/download/v${dep_zlib#zlib-}/${dep_zlib}.tar.gz"
    ) || return 1
  else
    echo "WARN: 无法解析 util/build-win32.sh 的依赖版本, 回退到上游下载" >&2
  fi

  log "Running util/build-win32.sh (watchdog: 6min idle kill)"
  run_with_watchdog 360 bash util/build-win32.sh
}

# ---------- 下载 ----------
ROOT_DIR="$(pwd)"
download "https://openresty.org/download/openresty-${VERSION}.tar.gz"
download "https://github.com/chobits/ngx_http_proxy_connect_module/archive/refs/tags/${PROXY_CONNECT_VER}.tar.gz" \
  "proxy-connect-${PROXY_CONNECT_VER}.tar.gz"
tar xzf "proxy-connect-${PROXY_CONNECT_VER}.tar.gz"

# ---------- 构建(带重试) ----------
# CI Windows runner 上 MinGW gcc 偶发挂死且无法在进程内恢复, 只能整体
# 重试; 每次 attempt_build 从干净源码树开始(含全部平台适配 sed)。
BUILD_OK=0
for attempt in 1 2 3; do
  log "构建尝试 ${attempt}/3"
  cd "$ROOT_DIR"
  # 每次尝试都从干净源码树重新应用下游补丁, 摘要文件随之清空, 避免重试后重复记录
  : > "$PATCH_SUMMARY"
  rc=0
  attempt_build || rc=$?
  if [ "$rc" = "0" ]; then
    BUILD_OK=1
    break
  fi
  log "构建尝试 ${attempt} 失败 (exit $rc), 清理后重试"
done
[ "$BUILD_OK" = "1" ] || { echo "ERROR: build failed after 3 attempts" >&2; exit 1; }

# ---------- 打包 ----------
# 默认 conf 监听 8080 (与 Linux/macOS 一致): 普通用户也能直接启动
log "默认 conf 监听端口改为 8080"
sed -i -E 's/^([[:space:]]*listen[[:space:]]+)80;/\1 8080;/' conf/nginx.conf conf/nginx.conf.default
grep -qE '^[[:space:]]*listen[[:space:]]+8080;' conf/nginx.conf || {
  echo "ERROR: 默认 conf 监听端口未改为 8080" >&2; exit 1; }

# 上游 configure 带 -g, nginx.exe/luajit.exe 含完整调试符号 (约 44MB);
# 发布包不需要调试符号, 打包前 strip (只影响符号表, 不影响可执行代码)
log "strip 调试符号"
strip -s nginx.exe luajit.exe lua51.dll 2>/dev/null || true

log "Running util/package-win32.sh"
bash util/package-win32.sh

# Find the generated zip and rename to our convention
ZIPFILE=$(find . -maxdepth 1 -name '*.zip' | head -1)
if [ -z "$ZIPFILE" ]; then
  echo "ERROR: No zip file generated by package-win32.sh"
  exit 1
fi
PKG_DIR=$(basename "${ZIPFILE%.zip}")

# 补充 start.bat (双击/任意 CWD 都能启动) 与说明: 上游 README-windows 没有
# 写清 prefix=. 要求当前目录为包根, 也没有说明 resty 需要 Perl
cat > "$PKG_DIR/start.bat" <<'EOF'
@echo off
cd /d "%~dp0"
"%~dp0nginx.exe" -p . %*
EOF
cat > "$PKG_DIR/README.txt" <<EOF
OpenResty $VERSION 便携版 (Windows $ARCH, MSYS2)
发行版本: $DIST_VERSION

运行:
  start.bat          # 自动切到包目录并启动 (可在任意目录双击)
  .\nginx.exe -p .   # 或在包根目录手动运行

- 默认 conf 监听 8080 端口
- resty.bat / resty 是 Perl 脚本, 需要系统安装 Perl (如 Strawberry Perl)
- Windows 构建基于 MSYS2 工具链, 适合开发/测试/轻量场景
- 第三方组件许可证见 THIRD_PARTY_LICENSES.txt

下游源码补丁 (由 build-openresty 评审维护; 本包是在 OpenResty 官方源码上应用下游补丁的
发行包, 不是 OpenResty 官方原版发行包; 补丁来源、适用范围与移除条件见仓库 README):
$(patch_readme)

Windows 官方构建的已知限制:
  - 仅支持 select/poll IO 模型, 不支持 IOCP; 高并发场景不建议用于生产
  - 多 worker 时只有第一个 worker 真正处理请求 (worker_processes 多开无效)
  - worker_connections 受 FD_SETSIZE=1024 限制, 并发连接数不能超过 1024
  - 不支持 UDP/QUIC; 配置里写 "use epoll" 会报错 (只支持 select/poll)
  - nginx -s <signal> 需要在能定位 conf 的目录运行; 用 start.bat -s ... 即可
EOF

# 第三方许可证汇总 (版本跟随上游 util/build-win32.sh)
SSL_V="$(sed -n 's/^OPENSSL=//p' util/build-win32.sh | head -1)"
PCRE_V="$(sed -n 's/^PCRE=//p' util/build-win32.sh | head -1)"
ZLIB_V="$(sed -n 's/^ZLIB=//p' util/build-win32.sh | head -1)"
LUAJIT_COPYRIGHT="$(ls -d bundle/LuaJIT-*/COPYRIGHT 2>/dev/null | head -1)"
{
  echo "OpenResty $VERSION 便携版 (Windows $ARCH, MSYS2) — 第三方组件许可证"
  echo
  echo "OpenResty 本体版权与许可见包内 COPYRIGHT。"
  echo "本包内含以下第三方组件:"
  echo "  OpenSSL $SSL_V    Apache License 2.0"
  echo "  PCRE2 $PCRE_V     BSD-3-Clause"
  echo "  zlib $ZLIB_V      zlib License"
  echo "  LuaJIT            MIT"
  echo
  for spec in \
    "OpenSSL $SSL_V|objs/lib/$SSL_V/LICENSE.txt" \
    "PCRE2 $PCRE_V|objs/lib/$PCRE_V/LICENCE.md" \
    "zlib $ZLIB_V|objs/lib/$ZLIB_V/LICENSE" \
    "LuaJIT|$LUAJIT_COPYRIGHT"; do
    name="${spec%%|*}"
    file="${spec#*|}"
    echo "=================================================================="
    echo "== ${name}"
    echo "=================================================================="
    if [ -f "$file" ]; then
      cat "$file"
    else
      echo "(许可证文件未在构建树中找到: ${file}; 请参见上游发布包)"
    fi
    echo
  done
} > "$PKG_DIR/THIRD_PARTY_LICENSES.txt"

unix2dos -q "$PKG_DIR/start.bat" "$PKG_DIR/README.txt" "$PKG_DIR/THIRD_PARTY_LICENSES.txt"
zip -q "$ZIPFILE" "$PKG_DIR/start.bat" "$PKG_DIR/README.txt" "$PKG_DIR/THIRD_PARTY_LICENSES.txt"

DIST="openresty-${DIST_VERSION}-windows-${ARCH}-msys2"
mv "$ZIPFILE" "../${DIST}.zip"
cd ..
sha256sum "${DIST}.zip" > "${DIST}.zip.sha256"

# ---------- 解包冒烟 ----------
# 解包 zip 产物再验证: 官方 win 包编译期 prefix 为空, nginx 以 cwd 为
# prefix, 天然便携。断言静态页 + Lua content (后者验证 LuaJIT 运行时加载),
# 以及单请求内大量 ngx.flush() 可正常完成 (功能验证; Windows 无 /proc, 不做
# 内存增长门禁)。
# 注意: nginx.exe 在 CI 的 msys2 shell 里前台运行会阻塞 bash, 必须 & 后台
# 启动; curl 探测加 --max-time 防连接挂起。
WPORT=18480
cleanup_smoke() { taskkill //F //IM nginx.exe >/dev/null 2>&1 || true; }
trap cleanup_smoke EXIT
log "解包冒烟验证 (静态 + Lua + ngx.flush, 端口 $WPORT)"
VERIFY=".or-win-verify.$$"
rm -rf "$VERIFY"; mkdir "$VERIFY"
unzip -q "${DIST}.zip" -d "$VERIFY"
cd "$VERIFY"/$(ls "$VERIFY" | head -1)
cp conf/nginx.conf conf/nginx.conf.orig
cat > conf/nginx.conf <<EOF
worker_processes 1;
error_log logs/error.log warn;
pid logs/nginx.pid;
events { worker_connections 128; }
http {
  access_log off;
  server {
    listen 127.0.0.1:$WPORT;
    location = /s { default_type text/plain; return 200 "win-smoke-static-ok"; }
    location = /lua { default_type text/plain; content_by_lua_block { ngx.print("win-smoke-lua-ok") } }
    location = /flush {
      default_type text/plain;
      content_by_lua_block {
        ngx.send_headers()  -- 还没有任何输出时 ngx.flush() 会返回 "nothing to flush"
        for _ = 1, 50000 do
          local ok, err = ngx.flush(true)
          if not ok then
            ngx.print("win-smoke-flush-failed: ", err)
            return
          end
        end
        ngx.print("win-smoke-flush-ok")
      }
    }
  }
}
EOF
./nginx.exe -p . > "$PWD/nginx-smoke.out" 2>&1 &
NGX_PID=$!
READY=0
for _ in $(seq 1 50); do
  if curl -sf --max-time 2 -o /dev/null "http://127.0.0.1:$WPORT/s" 2>/dev/null; then READY=1; break; fi
  kill -0 "$NGX_PID" 2>/dev/null || break
  sleep 0.2
done
if [ "$READY" != "1" ]; then
  echo "ERROR: nginx.exe did not become ready on port $WPORT" >&2
  cat logs/error.log >&2 || true
  cat nginx-smoke.out >&2 || true
  exit 1
fi
body="$(curl -sf --max-time 5 "http://127.0.0.1:$WPORT/s")"
[ "$body" = "win-smoke-static-ok" ] || { echo "ERROR: static assertion failed: $body" >&2; exit 1; }
body="$(curl -sf --max-time 5 "http://127.0.0.1:$WPORT/lua")"
[ "$body" = "win-smoke-lua-ok" ] || { echo "ERROR: lua assertion failed: $body" >&2; exit 1; }
body="$(curl -sf --max-time 60 "http://127.0.0.1:$WPORT/flush")"
[ "$body" = "win-smoke-flush-ok" ] || { echo "ERROR: ngx.flush assertion failed: $body" >&2; exit 1; }
log "解包冒烟通过"
./nginx.exe -p . -s quit >/dev/null 2>&1 || true
sleep 1
cleanup_smoke
cd ../..
rm -rf "$VERIFY"
trap - EXIT

log "Done: $(pwd)/${DIST}.zip"
