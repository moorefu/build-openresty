#!/bin/bash
# CentOS 7 已于 2024-06-30 EOL，官方 yum 源已失效（mirrorlist 404 / vault 403）。
# 本脚本在 manylinux2014（CentOS 7.9）容器内、执行 build-openresty.sh 之前运行，
# 按架构处理 yum 源：
#   x86_64  base/updates/extras -> mirrors.aliyun.com/centos-vault/7.9.2009
#           （镜像自带源失效，阿里云 vault 有 x86_64）
#   aarch64 base/updates/extras 保持镜像自带源不动
#           （阿里云/清华 vault 均无 aarch64 目录 404；manylinux2014_aarch64
#            自带源可用，build-memcached 的 aarch64 CI 一直如此使用）
#   两架构  epel -> mirrors.aliyun.com/epel-archive/7（提供 perl-IPC-Cmd 等）
set -e

ARCH="$(uname -m)"

if [ "$ARCH" = "x86_64" ]; then
  # 覆盖 CentOS base/updates/extras 源（vault 目录使用 7.9.2009）
  cat > /etc/yum.repos.d/CentOS-Base.repo <<'EOF'
[base]
name=CentOS-7.9.2009 - Base (aliyun vault)
baseurl=https://mirrors.aliyun.com/centos-vault/7.9.2009/os/$basearch/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7
enabled=1

[updates]
name=CentOS-7.9.2009 - Updates (aliyun vault)
baseurl=https://mirrors.aliyun.com/centos-vault/7.9.2009/updates/$basearch/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7
enabled=1

[extras]
name=CentOS-7.9.2009 - Extras (aliyun vault)
baseurl=https://mirrors.aliyun.com/centos-vault/7.9.2009/extras/$basearch/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7
enabled=1
EOF

  # 移除其他已失效的 CentOS repo，避免干扰
  rm -f /etc/yum.repos.d/CentOS-CR.repo \
        /etc/yum.repos.d/CentOS-Debuginfo.repo \
        /etc/yum.repos.d/CentOS-fasttrack.repo \
        /etc/yum.repos.d/CentOS-Media.repo \
        /etc/yum.repos.d/CentOS-SCLo-scl-rh.repo \
        /etc/yum.repos.d/CentOS-Sources.repo \
        /etc/yum.repos.d/CentOS-Updates.repo \
        /etc/yum.repos.d/CentOS-Extras.repo \
        /etc/yum.repos.d/CentOS-Vault.repo \
        /etc/yum.repos.d/CentOS-x86_64-kernel.repo
else
  echo "==> aarch64: 保留镜像自带 base/updates/extras 源 (aliyun vault 无 aarch64)"
fi

# EPEL（提供 perl-Text-Template 等）：切换到阿里云 epel-archive。
# EPEL 7 已归档。旧版 epel-release 的 epel.repo 是 mirrorlist= + 注释掉的
# download.fedoraproject.org；新版 (7-14, 2026-12 起进入 manylinux2014 镜像) 改成
# metalink= 指向已失效的 metalink 服务, baseurl 则是占位符 download.example,
# yum 会一直卡在这个不可达的源上。这里不依赖具体形态: 一律注释掉
# metalink/mirrorlist, 启用 baseurl, 并把 EPEL 7 的已知地址前缀改写到 epel-archive。
fix_epel_repos() {
  local f
  for f in /etc/yum.repos.d/epel.repo /etc/yum.repos.d/epel-testing.repo; do
    [ -f "$f" ] || continue
    # 注意分隔符: 模式里的 \| 是 BRE 交替, 不能再用 | 作 s 命令的分隔符
    sed -i \
      -e 's,^\(metalink\|mirrorlist\)=,#\1=,' \
      -e 's|^#baseurl=|baseurl=|' \
      -e 's#\(https\?://\)\(download\.example\|download\.fedoraproject\.org\|dl\.fedoraproject\.org\)/pub/epel/#\1mirrors.aliyun.com/epel-archive/#g' \
      "$f"
  done
}

# 镜像已预装 epel-release 时必须先改写, 否则下一步 yum 就会卡在坏源上
fix_epel_repos
yum install -y epel-release || true
# 刚安装的 epel-release (若原先没有) 按同样规则改写
fix_epel_repos

# 清缓存并验证
yum clean all >/dev/null 2>&1 || true
echo "==> yum repos fixed:"
yum repolist 2>&1 | tail -5
