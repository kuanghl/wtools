# 源切换

```sh
# ==============================================================================
# 包管理速查（安装 / 卸载 / 搜索 / 更新）
# ==============================================================================
#
# RHEL -- AlmaLinux / Rocky / CentOS 8+ / Fedora / openEuler: dnf / yum
#   install : dnf install -y <pkg>
#   remove  : dnf remove <pkg>          # autoremove: dnf autoremove <pkg>
#   search  : dnf search <keyword>      # 已装: dnf list installed | grep <pkg>
#   update  : dnf update                # ⚠ 直接升级已装包（= upgrade），不是"只刷索引"
#   upgrade : dnf upgrade               # 同 update，同义词
#   refresh : dnf makecache             # 相当于 apt 的 update（刷新元数据缓存）
#   check   : dnf check-update          # 只看可更新列表，不安装
#   distro  : dnf distro-sync           # 同步到仓库当前版本（可降级）
#   major   : dnf system-upgrade        # 跨大版本（Fedora 需装 dnf-plugin-system-upgrade）
#
# CentOS 7 / AnolisOS 7.9: yum
#   install : yum install -y <pkg>
#   remove  : yum remove <pkg>
#   search  : yum search <keyword>
#   update  : yum update                # 升级已装包（= upgrade）
#   upgrade : yum upgrade
#   refresh : yum makecache
#   check   : yum check-update
#   major   : 无内置，通常用 yum update 后手动处理 / 或升级到 8 用 ELevate
#
# Debian -- Debian / Ubuntu / Linux Mint: apt
#   install : apt install -y <pkg>
#   remove  : apt remove <pkg>          # purge: apt purge <pkg>（连配置删）
#   search  : apt search <keyword>      # 已装: apt list --installed | grep <pkg>
#   update  : apt update                # ⚠ 只刷新索引，不装任何包（必先执行）
#   upgrade : apt upgrade               # 升级已装包，不装新依赖、不删包
#   full    : apt full-upgrade          # 允许装新依赖/删包（旧名 dist-upgrade）
#   autorm  : apt autoremove
#   major   : do-release-upgrade        # 跨大版本升级
#
# Alpine: apk
#   install : apk add <pkg>
#   remove  : apk del <pkg>
#   search  : apk search <keyword>      # 已装: apk info
#   update  : apk update                # ⚠ 只刷新索引
#   upgrade : apk upgrade               # 升级已装包
#   autorm  : apk del $(apk info -R <pkg> | tail -n +2)   # 无内置 autoremove，需手写
#
# NixOS: nix
#   install : nix profile install nixpkgs#<pkg>    # 传统: nix-env -iA nixpkgs.<pkg>
#   remove  : nix profile remove nixpkgs#<pkg>     # 传统: nix-env -e <pkg>
#   search  : nix search nixpkgs <keyword>
#   update  : nix-channel --update                 # 传统 channel（≈ apt update）
#             nix flake update                     # flake 玩法（≈ apt update）
#   upgrade : nix-env -u                           # 传统用户环境升级
#             sudo nixos-rebuild switch            # 正统：按 configuration.nix 重建系统
#   garbage : nix-collect-garbage -d               # 清理旧 generation（≈ autoremove）
#
# FreeBSD(No Linux): pkg
#   install : pkg install -y <pkg>
#   remove  : pkg delete <pkg>
#   search  : pkg search <keyword>      # 已装: pkg info | grep <pkg>
#   update  : pkg update                # ⚠ 只更新仓库目录（≈ apt update）
#   upgrade : pkg upgrade               # 升级已装包
#   autorm  : pkg autoremove            # 清理孤儿依赖
#   major   : freebsd-update upgrade -r 15.0-RELEASE   # 系统大版本
#
# ==============================================================================
# 核心差异（最易踩坑）
# ==============================================================================
#   apt / apk / pkg 系：    update=只刷索引, upgrade=升级包         → 两步走
#   dnf / yum 系：          update=就是升级包（= upgrade）, 刷索引用 makecache 或自动  → 一步走
#   NixOS：                 nix-channel --update 刷索引, nixos-rebuild switch 升级
#
# 标准用法：
#   apt   : sudo apt update && sudo apt upgrade
#   apk   : sudo apk update && sudo apk upgrade
#   pkg   : sudo pkg update && sudo pkg upgrade
#   dnf   : sudo dnf upgrade              # 一步到位
#   yum   : sudo yum update               # 一步到位
# ==============================================================================
```

## AnolisOS 7.9

```sh
# 备份源
sudo mkdir -p /etc/yum.repos.d/backup && sudo mv /etc/yum.repos.d/*.repo /etc/yum.repos.d/backup/ 2>/dev/null

# 切换源为阿里源（Anolis 基础仓库：Base / Updates / Extras / Plus）
sudo tee /etc/yum.repos.d/AnolisOS-Base.repo > /dev/null <<'EOF'
[base]
name=AnolisOS-$releasever - Base
baseurl=https://mirrors.aliyun.com/anolis/$releasever/os/$basearch/os/
gpgcheck=1
gpgkey=https://mirrors.aliyun.com/anolis/RPM-GPG-KEY-AnolisOS

[updates]
name=AnolisOS-$releasever - Updates
baseurl=https://mirrors.aliyun.com/anolis/$releasever/updates/$basearch/os/
gpgcheck=1
gpgkey=https://mirrors.aliyun.com/anolis/RPM-GPG-KEY-AnolisOS

[extras]
name=AnolisOS-$releasever - Extras
baseurl=https://mirrors.aliyun.com/anolis/$releasever/extras/$basearch/os/
gpgcheck=1
gpgkey=https://mirrors.aliyun.com/anolis/RPM-GPG-KEY-AnolisOS

[Plus]
name=AnolisOS-$releasever - Plus
baseurl=https://mirrors.aliyun.com/anolis/$releasever/Plus/$basearch/os/
gpgcheck=1
gpgkey=https://mirrors.aliyun.com/anolis/RPM-GPG-KEY-AnolisOS
enabled=0
EOF

# SCL 仓库（供 devtoolset 使用，Anolis 7.9 与 CentOS 7.9 二进制兼容，复用 centos-vault）
sudo tee /etc/yum.repos.d/CentOS-Vault.repo > /dev/null <<'EOF'
[vault-sclo]
name=CentOS-7.9.2009 - Vault SCL
baseurl=https://mirrors.aliyun.com/centos-vault/7.9.2009/sclo/x86_64/sclo/
gpgcheck=0
enabled=1

[vault-rh]
name=CentOS-7.9.2009 - Vault RH
baseurl=https://mirrors.aliyun.com/centos-vault/7.9.2009/sclo/x86_64/rh/
gpgcheck=0
enabled=1
EOF

# 切换阿里源生效并验证
sudo yum clean all && sudo yum makecache fast && yum repolist

# 源回滚
sudo rm -f /etc/yum.repos.d/*.repo
sudo mv /etc/yum.repos.d/backup*/*.repo /etc/yum.repos.d/ 2>/dev/null
sudo yum clean all && sudo yum makecache
```

## CentOS7.9

```sh
# 备份源
sudo mkdir -p /etc/yum.repos.d/backup && sudo mv /etc/yum.repos.d/*.repo /etc/yum.repos.d/backup/ 2>/dev/null

# 切换源为阿里源
sudo tee /etc/yum.repos.d/CentOS-Base.repo > /dev/null <<'EOF'
[base]
name=CentOS-7.9.2009 - Base
baseurl=https://mirrors.aliyun.com/centos/7.9.2009/os/$basearch/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7

[updates]
name=CentOS-7.9.2009 - Updates
baseurl=https://mirrors.aliyun.com/centos/7.9.2009/updates/$basearch/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7

[extras]
name=CentOS-7.9.2009 - Extras
baseurl=https://mirrors.aliyun.com/centos/7.9.2009/extras/$basearch/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7

[centosplus]
name=CentOS-7.9.2009 - Plus
baseurl=https://mirrors.aliyun.com/centos/7.9.2009/centosplus/$basearch/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7
enabled=0
EOF

sudo tee /etc/yum.repos.d/CentOS-Vault.repo > /dev/null <<'EOF'
[vault-sclo]
name=CentOS-7.9.2009 - Vault SCL
baseurl=https://mirrors.aliyun.com/centos-vault/7.9.2009/sclo/x86_64/sclo/
gpgcheck=0
enabled=1

[vault-rh]
name=CentOS-7.9.2009 - Vault RH
baseurl=https://mirrors.aliyun.com/centos-vault/7.9.2009/sclo/x86_64/rh/
gpgcheck=0
enabled=1
EOF

# 切换阿里源生效并验证
sudo yum clean all && sudo yum makecache fast && yum repolist

# 源回滚
sudo rm -f /etc/yum.repos.d/*.repo
sudo mv /etc/yum.repos.d/backup*/*.repo /etc/yum.repos.d/ 2>/dev/null
sudo yum clean all && sudo yum makecache
```

## CentOS8.5

```sh
# 备份源
sudo mkdir -p /etc/yum.repos.d/backup && sudo mv /etc/yum.repos.d/*.repo /etc/yum.repos.d/backup/ 2>/dev/null

# BaseOS 源切换成阿里源
sudo tee /etc/yum.repos.d/CentOS-Linux-BaseOS.repo > /dev/null <<'EOF'
[baseos]
name=CentOS Linux 8.5.2111 - BaseOS
baseurl=https://mirrors.aliyun.com/centos-vault/8.5.2111/BaseOS/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-centosofficial
EOF

# AppStream 源切换成阿里源
sudo tee /etc/yum.repos.d/CentOS-Linux-AppStream.repo > /dev/null <<'EOF'
[appstream]
name=CentOS Linux 8.5.2111 - AppStream
baseurl=https://mirrors.aliyun.com/centos-vault/8.5.2111/AppStream/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-centosofficial
EOF

# Extras 源切换成阿里源
sudo tee /etc/yum.repos.d/CentOS-Linux-Extras.repo > /dev/null <<'EOF'
[extras]
name=CentOS Linux 8.5.2111 - Extras
baseurl=https://mirrors.aliyun.com/centos-vault/8.5.2111/extras/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-centosofficial
EOF

# PowerTools（默认启用）源切换成阿里源
sudo tee /etc/yum.repos.d/CentOS-Linux-PowerTools.repo > /dev/null <<'EOF'
[powertools]
name=CentOS Linux 8.5.2111 - PowerTools
baseurl=https://mirrors.aliyun.com/centos-vault/8.5.2111/PowerTools/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-centosofficial
enabled=1
EOF

# 切换阿里源生效并验证
sudo yum clean all && sudo yum makecache && yum repolist

# 源回滚
sudo rm -f /etc/yum.repos.d/*.repo
sudo mv /etc/yum.repos.d/backup*/*.repo /etc/yum.repos.d/ 2>/dev/null
sudo yum clean all && sudo yum makecache
```

## Ubuntu20.04

```sh
# 使用默认配置的单行源
ls -l /etc/apt/sources.list /etc/apt/sources.list.d/*.sources 2>/dev/null

# 备份源
sudo mkdir -p /etc/apt/backup && sudo cp /etc/apt/sources.list /etc/apt/backup/sources.list.bak

# 切换成阿里源
sudo sed -i -E 's|(cn\.)?archive\.ubuntu\.com|mirrors.aliyun.com|g; s|security\.ubuntu\.com|mirrors.aliyun.com|g' /etc/apt/sources.list

# 切换阿里源生效并验证
sudo apt-get clean && sudo apt-get update && sudo apt policy && sudo apt-cache policy

# 源回滚
sudo rm -f /etc/apt/sources.list
sudo cp /etc/apt/backup*/sources.list.bak /etc/apt/sources.list
sudo apt-get update
```

## Debian13

```sh
# 使用 deb822 格式的源
ls -l /etc/apt/sources.list /etc/apt/sources.list.d/*.sources 2>/dev/null

# 备份源
sudo mkdir -p /etc/apt/backup && sudo cp /etc/apt/sources.list.d/debian.sources /etc/apt/backup/

# 切换成阿里源
sudo mkdir -p /etc/apt/sources.list.d
sudo tee /etc/apt/sources.list.d/debian.sources > /dev/null <<'EOF'
Types: deb deb-src
URIs: https://mirrors.aliyun.com/debian
Suites: trixie trixie-updates trixie-backports
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb deb-src
URIs: https://mirrors.aliyun.com/debian-security
Suites: trixie-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

# 切换阿里源生效并验证
sudo apt-get clean
sudo apt-get update
sudo apt policy
sudo apt-cache policy

# 源回滚
sudo rm -f /etc/apt/sources.list.d/debian.sources
sudo cp /etc/apt/backup*/debian.sources /etc/apt/sources.list.d/ 2>/dev/null
sudo apt-get update
```

## Ubuntu24.04

```sh
# 使用 deb822 格式的源
ls -l /etc/apt/sources.list /etc/apt/sources.list.d/*.sources 2>/dev/null

# 备份源
sudo mkdir -p /etc/apt/backup && sudo cp /etc/apt/sources.list.d/ubuntu.sources /etc/apt/backup/

# 切换成阿里源
sudo mkdir -p /etc/apt/sources.list.d
sudo tee /etc/apt/sources.list.d/ubuntu.sources > /dev/null <<'EOF'
Types: deb deb-src
URIs: http://mirrors.aliyun.com/ubuntu/
Suites: noble noble-updates noble-backports
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb deb-src
URIs: http://mirrors.aliyun.com/ubuntu/
Suites: noble-security
Components: main universe restricted multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF

# 切换阿里源生效并验证
sudo apt-get clean
sudo apt-get update
sudo apt policy
sudo apt-cache policy

# 源回滚
sudo rm -f /etc/apt/sources.list.d/ubuntu.sources
sudo cp /etc/apt/backup*/ubuntu.sources /etc/apt/sources.list.d/ 2>/dev/null
sudo apt-get update
```

## Rocky Linux 10.3 

```sh
# 1. 备份源
sudo mkdir -p /etc/yum.repos.d/backup && sudo mv /etc/yum.repos.d/*.repo /etc/yum.repos.d/backup/ 2>/dev/null || true

# 2. BaseOS 源切换成阿里源
sudo tee /etc/yum.repos.d/Rocky-BaseOS.repo > /dev/null <<'EOF'
[baseos]
name=Rocky Linux $releasever - BaseOS
baseurl=https://mirrors.aliyun.com/rockylinux/$releasever/BaseOS/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-10
EOF

# 3. AppStream 源切换成阿里源
sudo tee /etc/yum.repos.d/Rocky-AppStream.repo > /dev/null <<'EOF'
[appstream]
name=Rocky Linux $releasever - AppStream
baseurl=https://mirrors.aliyun.com/rockylinux/$releasever/AppStream/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-10
EOF

# 4. CRB（默认启用，替代 CentOS 8 的 PowerTools）源切换成阿里源
sudo tee /etc/yum.repos.d/Rocky-CRB.repo > /dev/null <<'EOF'
[crb]
name=Rocky Linux $releasever - CRB
baseurl=https://mirrors.aliyun.com/rockylinux/$releasever/CRB/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-10
enabled=1
EOF

# 5. 切换阿里源生效并验证
sudo dnf clean all && sudo dnf makecache && dnf repolist

# 6. 源回滚（需要时手动执行，或取消注释）
sudo rm -f /etc/yum.repos.d/*.repo
sudo mv /etc/yum.repos.d/backup/*.repo /etc/yum.repos.d/ 2>/dev/null || true
sudo dnf clean all && sudo dnf makecache
```

