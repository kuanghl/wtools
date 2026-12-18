#!/bin/bash

# ==============================================================================
# Script: switch_rocky10_repo.sh
# Description: Idempotently switch Rocky Linux 10.x YUM/DNF repositories to
#              Aliyun mirrors.
# Run: sudo ./switch_rocky10_repo.sh
# ==============================================================================

set -e # Exit immediately if a command exits with a non-zero status

# ------------------------------------------------------------------------------
# Function: check_root
# ------------------------------------------------------------------------------
check_root() {
    if [ "$EUID" -ne 0 ]; then
        echo "Error: This script must be run as root." >&2
        exit 1
    fi
}

# ------------------------------------------------------------------------------
# Function: backup_existing_repos
# ------------------------------------------------------------------------------
backup_existing_repos() {
    local backup_dir="/etc/yum.repos.d/backup_$(date +%Y%m%d_%H%M%S)"

    echo "--> Backing up existing repository files to ${backup_dir}..."
    mkdir -p "${backup_dir}"

    if ls /etc/yum.repos.d/*.repo &>/dev/null; then
        mv /etc/yum.repos.d/*.repo "${backup_dir}/"
        echo "    Backup completed."
    else
        echo "    No existing .repo files found. Skipping backup."
    fi
}

# ------------------------------------------------------------------------------
# Function: setup_baseos_repo
# ------------------------------------------------------------------------------
setup_baseos_repo() {
    echo "--> Configuring Aliyun BaseOS repository..."
    cat > /etc/yum.repos.d/Rocky-BaseOS.repo <<'EOF'
[baseos]
name=Rocky Linux $releasever - BaseOS
baseurl=https://mirrors.aliyun.com/rockylinux/$releasever/BaseOS/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-10
EOF
}

# ------------------------------------------------------------------------------
# Function: setup_appstream_repo
# ------------------------------------------------------------------------------
setup_appstream_repo() {
    echo "--> Configuring Aliyun AppStream repository..."
    cat > /etc/yum.repos.d/Rocky-AppStream.repo <<'EOF'
[appstream]
name=Rocky Linux $releasever - AppStream
baseurl=https://mirrors.aliyun.com/rockylinux/$releasever/AppStream/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-10
EOF
}

# ------------------------------------------------------------------------------
# Function: setup_crb_repo
# Description: Rocky Linux 10 uses CRB (CodeReady Builder) instead of PowerTools.
# ------------------------------------------------------------------------------
setup_crb_repo() {
    echo "--> Configuring Aliyun CRB repository..."
    cat > /etc/yum.repos.d/Rocky-CRB.repo <<'EOF'
[crb]
name=Rocky Linux $releasever - CRB
baseurl=https://mirrors.aliyun.com/rockylinux/$releasever/CRB/$basearch/os/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-10
enabled=1
EOF
}

# ------------------------------------------------------------------------------
# Function: refresh_package_cache
# ------------------------------------------------------------------------------
refresh_package_cache() {
    echo "--> Cleaning and rebuilding DNF/YUM cache..."
    dnf clean all || yum clean all
    dnf makecache || yum makecache
    echo "    Cache rebuilt successfully."
}

# ------------------------------------------------------------------------------
# Function: verify_repos
# ------------------------------------------------------------------------------
verify_repos() {
    echo "--> Active YUM/DNF repositories:"
    dnf repolist || yum repolist
}

# ==============================================================================
# Main Execution Flow
# ==============================================================================
main() {
    echo "=========================================="
    echo " Starting Rocky Linux 10 Repository Switch "
    echo "=========================================="

    check_root
    backup_existing_repos
    setup_baseos_repo
    setup_appstream_repo
    setup_crb_repo
    refresh_package_cache
    verify_repos

    echo "=========================================="
    echo " Repository switch completed successfully!"
    echo "=========================================="
}

# Execute the main function
main