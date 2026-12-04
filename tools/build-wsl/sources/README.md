# 源切换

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