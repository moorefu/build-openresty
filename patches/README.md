# 补丁清单与补丁管理

本文件是 `patches/` 目录的单一事实来源: 每个补丁的用途、来源、SHA-256、应用顺序、
适用范围与移除条件都记录在这里。Release 说明直接嵌入本文件, 包内 `README.txt`
列出该包实际应用的下游补丁及其 SHA-256。

由本仓库构建的发行包都在 OpenResty 官方源码上应用了下表补丁, **不是 OpenResty
官方原版发行包**。

## 补丁一览

| 文件 | 类别 | 应用对象 | 用途 |
| --- | --- | --- | --- |
| `proxy_connect_1311.patch` | 构建适配 | nginx 核心（1.31+） | nginx 1.31+ 内置 CONNECT 请求行解析后的核心适配 |
| `proxy_connect_module_1311.patch` | 构建适配 | ngx_http_proxy_connect_module | 与上一条配套的模块侧适配 |
| `resty-cli-portable.patch` | 构建适配 | configure 产物 `build/resty-cli-*/bin/resty` | 还原 FindBin 便携路径推导，并注入按脚本位置定位的 lua 搜索路径 |
| `ngx_lua-flush-buf.patch` | **下游源码修复（临时）** | configure 产物 `build/ngx_lua-*/src/` | `ngx.flush()` 的 flush buf 每请求只分配一次（lua-nginx-module #2551） |

- **构建适配**补丁随构建长期存在（接入内置模块、便携化），机制说明见主
  `README.md` 的「便携补丁说明」。
- **下游源码修复**补丁是临时措施：上游问题确认后由本仓库评审维护，上游修复进入
  OpenResty 发布包后移除。这类补丁由 `apply-ngx-lua-patches.sh` 统一应用，记录见下文。

## 发行版本命名

带下游源码修复的发行必须使用**新的、不可混淆的发行版本号**，不得与上游 OpenResty
版本号相同，也不得复用已有 tag / 归档名表示不同的制品：

- 上游版本（如 `1.31.9.1`）：实际构建的 OpenResty 源码版本。包内顶层目录
  `openresty-<上游版本>/`、`nginx -V` 输出、Runtime 目录契约均按上游版本，不随
  发行版本变化。
- 发行版本（如 `1.31.9.1.post1`）：只用于 tag 与产物文件名，是 CI 的
  `release_version` 输入（构建脚本的环境变量 `DIST_VERSION`）。
- 机械门禁：补丁实际应用时，发行版本与上游版本相同会让构建中止
  （`apply-ngx-lua-patches.sh`）；CI 的 `prepare` 与 `release` job 还会拒绝覆盖
  已存在的 tag（除非显式设置 `allow_existing_tag`）。

## 下游源码修复补丁记录

### `ngx_lua-flush-buf.patch` — `ngx.flush()` 的 flush buf 每请求只分配一次

| 项目 | 内容 |
| --- | --- |
| 官方 Issue | <https://github.com/openresty/lua-nginx-module/issues/2551> |
| 官方 PR | 待提交；提交后在此回填链接 |
| 引入问题的上游变更 | lua-nginx-module [#2518](https://github.com/openresty/lua-nginx-module/pull/2518)（合并提交 `84cc2015`，2026-08-14） |
| 对应 OpenResty 版本 | 1.31.9.1（内置 ngx_lua v0.10.32rc8，nginx 1.31.9） |
| 受影响的 ngx_lua 版本 | v0.10.32rc4 起（含 #2518 的首个发布）至上游修复所在版本之前 |
| SHA-256 | `cce50e452138ed5af59d5d92507e1b7f35b6d54e8c714c9a294f1bf211717d10` |
| 应用对象 | `build/ngx_lua-<版本>/src/ngx_http_lua_util.h`、`src/ngx_http_lua_common.h` |
| 应用时机 | `./configure` 之后、`make` 之前；Linux / macOS / Windows 三个构建脚本共用 `apply-ngx-lua-patches.sh` |
| 应用顺序 | 独立补丁，与其他补丁无依赖（在 proxy_connect、resty CLI 补丁之后调用，仅为脚本内顺序） |
| 适用范围 | 按源码形态判定，不按版本号，见下节 |
| 移除条件 | 上游修复进入 OpenResty 发布包，见下文 |

**问题**：自 #2518 起，每次 `ngx.flush()` 都从 `r->pool` 新分配一个不带 tag 的
`ngx_buf_t`（x86_64 上 80 B），直到请求结束才释放。长时间的流式响应按小块 flush
时，单个请求的内存随 flush 次数线性增长（每传输 1 MiB、每 4 KiB flush 一次，约增长
20 KiB/MiB）。

**修复**：flush buf 改为每个请求只分配一次并缓存在 `ctx->flush_buf`，该请求的所有
flush chain link 共享它。

**与 #2518 的关系**：#2518 修复的是"flush buf 仍在输出队列里就被提前回收，导致
writer 里出现 zero size buf"。本补丁完整保留该修复——flush buf 仍然不带 tag、永不
进入 `ctx->free_bufs`，因此不会被回收再用；多条 link 同时指向它时（例如排在未发出
的数据后面），`ngx_chain_update_chains()` 只回收 link、不触碰 buf，
`ngx_alloc_chain_link()` 经 `pool->chain` 复用 link。

**来源与审查**：

- 修复思路与初始 diff 由 #2551 的 issue 正文给出（作者 @niko：flush buf 每请求
  分配一次、不带 tag）。本仓库将其整理为不依赖任何下游产品的通用修复并补充测试。
- 候选补丁（SHA-256 `360800b1d3ba14dd3e2f66d7e2255ed1a1e0a74d7be263840bdc3135e61bd3d6`）
  经审查后调整：注释中"该 buf 创建后从不被修改"的表述过强（下游 filter 可能改写
  输入链上 buf 的标志位），改为只陈述本修复依赖的性质（不带 tag、不进入
  `ctx->free_bufs`）；行号按 v0.10.32rc8 重新生成。两版代码改动相同。
- 独立测量（nginx 1.31.9 + ngx_lua master，修复前后各构建一份，单请求 200,000 次
  `ngx.flush()`，`mallinfo2().uordblks` 口径，wait/chunk 四种组合）：修复前 glibc
  在用量增加 16,448,000 B（82.24 B/次），修复后增加 0 B。
- Test::Nginx 回归测试随上游 PR 提交（泄漏检测、限速排队、flush 等待、并发线程、
  gzip、body filter、子请求、TLS、HTTP/1.0、keepalive、客户端中止）。

### 适用范围判定（`apply-ngx-lua-patches.sh`）

脚本读取目标源码里 `ngx_http_lua_get_flush_chain()` 的函数体，按形态处理：

| 源码形态 | 处理 |
| --- | --- |
| 函数体含 `ctx->flush_buf`（上游已含修复） | 跳过，并提示应移除仓库补丁 |
| 函数体含 `ngx_http_lua_chain_get_free_buf`（早于 #2518，不存在按次分配） | 跳过 |
| 函数体含 `ngx_calloc_buf(r->pool)`（受影响） | 应用（只允许行号偏移，不做模糊匹配），并校验应用结果 |
| 其他，或补丁无法干净应用 | 中止构建，需人工核对 |

实际应用了补丁时，`DIST_VERSION` 不得等于上游版本（见「发行版本命名」）。

### 移除条件与步骤

1. **触发条件**：所构建的 OpenResty 发布包内置的 ngx_lua 已含上游修复。此时脚本
   自动报告"已含修复，应移除仓库补丁"并跳过，构建不受影响。
2. **移除步骤**：删除 `patches/ngx_lua-flush-buf.patch` → 删除
   `apply-ngx-lua-patches.sh` 中对应段落与本文件中的记录（脚本不再管理任何补丁时，
   连同三个构建脚本中的调用一并移除）→ 提交评审。
3. **不随补丁移除的部分**：`smoke-test.sh`、`ci-smoke-distro.sh`（`centos:7`，即
   真实 glibc 2.17 用户空间）与 Windows 解包冒烟里的 `ngx.flush()` 回归用例是
   永久发布门禁，继续防止同类问题回归。
4. **回退**：需要回退时使用不含本补丁的既有正式发行（其 `ngx.flush()` 存在上述
   内存增长问题）。

## 行为验证（发布门禁）

| 位置 | 覆盖 |
| --- | --- |
| `smoke-test.sh`（Linux / macOS） | 单请求 200,000 次 `ngx.flush()` 的 worker RSS 增量上限（仅 Linux）；同步 flush 字节完整；客户端暂不读取时输出在 nginx 内排队、恢复读取后字节完整；客户端中途断开后处理函数正常退出且日志无 `zero size buf` / alert / crit / error；后三项在 TLS 上重复 |
| `ci-smoke-distro.sh`（目标发行版容器） | 单请求 100,000 次 `ngx.flush()` 的 worker RSS 增量上限；flush 流字节完整 |
| `build-openresty-win.sh` 解包冒烟 | 单请求 50,000 次 `ngx.flush()` 正常完成（功能验证；Windows 无 `/proc`，不做内存门禁） |
