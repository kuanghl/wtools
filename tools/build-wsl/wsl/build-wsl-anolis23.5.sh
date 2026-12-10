#!/bin/bash

# Environment variables for the Anolis OS image
ARCH="x86_64"
OS_VER="23.5"
OS_ID="anolis"
ROOTFS_FN="AnolisOS-${OS_VER}-${ARCH}.qcow2"
ROOTFS_URL="https://mirrors.openanolis.cn/anolis/${OS_VER}/isos/GA/${ARCH}/${ROOTFS_FN}"

# Environment variables for Yuk7's wsldl
# icons.zip ships launchers for the distributions wsldl supports, Anolis is not
# one of them; the generic launcher registers the instance under its own exe name
LNCR_BLD="26032000"
LNCR_NAME="Anolis"
LNCR_FN="wsldl.exe"
LNCR_ZIPFN=${LNCR_NAME}${OS_VER}.exe
LNCR_URL="https://github.com/yuk7/wsldl/releases/download/${LNCR_BLD}/${LNCR_FN}"

# Waits until a file appears or disappears
# - $1   File path to wait for its existence
# - [$2] The string 'a' (default) to wait until the file appears, or 'd' to wait until the file disappears
# - [$3] Timeout in seconds
waitFile() {
  local START
  START=$(cut -d '.' -f 1 /proc/uptime)
  local MODE=${2:-"a"}
  until [[ "${MODE}" = "a" && -e "$1" ]] || [[ "${MODE}" = "d" && ( ! -e "$1" ) ]]; do
    sleep 1s
    if [ -n "$3" ]; then
      local NOW
      NOW=$(cut -d '.' -f 1 /proc/uptime)
      local ELAPSED=$(( NOW - START ))
      if [ $ELAPSED -ge "$3" ]; then break; fi
    fi
  done
  sleep 2s
}

# Create a work dir
mkdir -p wsl
cd wsl

# Download the Anolis OS image and Yuk7's WSLDL
wget --no-verbose ${ROOTFS_URL} -O ${ROOTFS_FN}
wget --no-verbose ${LNCR_URL} -O ${LNCR_FN}

# Mount the qcow2 image
sudo mkdir mntfs
sudo modprobe nbd
sudo qemu-nbd -c /dev/nbd0 --read-only ./${ROOTFS_FN}
waitFile /dev/nbd0p1 "a" 30

# Probe every block device instead of assuming a fixed layout, the image may
# keep the root on a plain partition or on LVM
sudo vgchange -ay > /dev/null 2>&1
ROOT_DEV=""
for DEV in /dev/nbd0* /dev/mapper/*; do
  [ -b "${DEV}" ] || continue
  sudo mount -o ro "${DEV}" mntfs 2> /dev/null || continue
  if [ ! -e mntfs/etc/os-release ]; then
    # Some cloud images keep the root on a btrfs subvolume
    sudo umount mntfs
    sudo mount -o ro,subvol=root "${DEV}" mntfs 2> /dev/null \
      || sudo mount -o ro,subvol=@ "${DEV}" mntfs 2> /dev/null || continue
  fi
  if [ -e mntfs/etc/os-release ] && grep -qE "^ID=\"?${OS_ID}\"?$" mntfs/etc/os-release; then
    ROOT_DEV=${DEV}
    break
  fi
  sudo umount mntfs
done
if [ -z "${ROOT_DEV}" ]; then
  echo "No Anolis ${OS_VER} root filesystem found in ${ROOTFS_FN}" >&2
  sudo vgchange -an > /dev/null 2>&1
  sudo qemu-nbd -d /dev/nbd0
  exit 1
fi

# Clone the qcow2 image contents to a writable directory
sudo cp -a mntfs rootfs

# Unmount the qcow2 image
sudo umount mntfs
sudo vgchange -an > /dev/null 2>&1
sudo qemu-nbd -d /dev/nbd0
waitFile /dev/nbd0p1 "d" 30
sudo rmmod nbd
sudo rmdir mntfs

# Clean up
rm ${ROOTFS_FN}

# Configure Alibaba Cloud mirrors for dnf
sudo sed -i 's|mirrors.openanolis.cn|mirrors.aliyun.com|g' rootfs/etc/yum.repos.d/*.repo

# WSL cannot relabel the extracted rootfs and the GA image ships an enabled
# account with a documented default password
sudo sed -i 's/^SELINUX=.*/SELINUX=permissive/' rootfs/etc/selinux/config
sudo sed -i 's/^anuser:\([^!][^:]*\)/anuser:!\1/' rootfs/etc/shadow

# Create a tar.gz of the rootfs
sudo tar -zcpf rootfs.tar.gz -C ./rootfs .
sudo chown "$(id -un)" rootfs.tar.gz

# Clean up
sudo rm -rf rootfs

# Create the distribution zip of WSL Anolis
mkdir out
mkdir dist
mv -f ${LNCR_FN} ./out/${LNCR_ZIPFN}
mv -f rootfs.tar.gz ./out/
pushd out
zip -r ../dist/Anolis${OS_VER}.zip ./*
popd

# Clean up
rm -rf out
