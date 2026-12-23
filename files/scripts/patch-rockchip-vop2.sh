#!/bin/bash
set -euxo pipefail

REL=$(basename "$(find /usr/src/kernels -mindepth 1 -maxdepth 1 -type d | head -1)")
echo "Kernel: ${REL}"

if [ "$(uname -m)" = aarch64 ]; then
    dnf -y install gcc dwarves
    CROSS_COMPILE_ARGS=
else
    dnf -y install gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu python3 dwarves
    CROSS_COMPILE_ARGS=ARCH=arm64\ CROSS_COMPILE=aarch64-linux-gnu-
fi

WD=/tmp/rockchip-module
rm -rf "${WD}"
mkdir -p "${WD}/drivers/gpu/drm/rockchip"

VER=$(basename /usr/src/kernels/* | cut -d- -f1)
SUF=$(basename /usr/src/kernels/* | cut -d- -f2-)
BASE=${VER}
case ${BASE} in *.0) BASE=${BASE%.0};; esac

case "${SUF}" in
  0.rc*.*g*)
    COMMIT=$(echo "${SUF}" | cut -d. -f3 | sed 's/^[0-9]*g//')
    echo "Fetching rockchip sources from git snapshot ${COMMIT}"
    curl -fsSL --retry 3 \
      "https://api.github.com/repos/torvalds/linux/contents/drivers/gpu/drm/rockchip?ref=${COMMIT}" \
      | python3 -c 'import json,sys; [print(u["download_url"]) for u in json.load(sys.stdin) if u["type"] == "file"]' \
      | while read -r u; do curl -fsSL --retry 3 -o "${WD}/drivers/gpu/drm/rockchip/$(basename "$u")" "$u"; done
    ;;
  0.rc*)
    RC=$(echo "${SUF}" | cut -d. -f2)
    KTAR="linux-${BASE}-${RC}.tar.xz"
    URL="https://cdn.kernel.org/pub/linux/kernel/v7.x/testing/${KTAR}"
    curl -fL --retry 3 -o /tmp/"${KTAR}" "${URL}"
    tar -xf /tmp/"${KTAR}" -C "${WD}" --strip-components=1 --wildcards 'linux-*/drivers/gpu/drm/rockchip/*'
    rm -f /tmp/"${KTAR}"
    ;;
  *)
    KTAR="linux-${BASE}.tar.xz"
    URL="https://cdn.kernel.org/pub/linux/kernel/v7.x/${KTAR}"
    curl -fL --retry 3 -o /tmp/"${KTAR}" "${URL}"
    tar -xf /tmp/"${KTAR}" -C "${WD}" --strip-components=1 --wildcards 'linux-*/drivers/gpu/drm/rockchip/*'
    rm -f /tmp/"${KTAR}"
    ;;
esac

SRC="${WD}/drivers/gpu/drm/rockchip/rockchip_vop2_reg.c"

if ! grep -q '{ 4096, 2304 }' "${SRC}"; then
    echo "VOP2 width cap already raised upstream, skipping module rebuild"
    if [ -n "${CROSS_COMPILE_ARGS}" ]; then
        dnf -y remove kernel-devel gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu
    else
        dnf -y remove kernel-devel gcc dwarves
    fi
    exit 0
fi
sed -i 's/{ 4096, 2304 }/{ 7680, 4320 }/g; s/{ 4096, 4320 }/{ 7680, 4320 }/g' "${SRC}"

make -C "/usr/src/kernels/${REL}" ${CROSS_COMPILE_ARGS} -j"$(nproc)" scripts
make -C "/usr/src/kernels/${REL}" \
     M="${WD}/drivers/gpu/drm/rockchip" \
     ${CROSS_COMPILE_ARGS} \
     -j"$(nproc)" modules

strip --strip-debug "${WD}/drivers/gpu/drm/rockchip/rockchipdrm.ko"

xz -dc /usr/lib/modules/${REL}/kernel/drivers/gpu/drm/rockchip/rockchipdrm.ko.xz > /tmp/rockchip-shipped.ko
TSHIP=$(readelf -SW /tmp/rockchip-shipped.ko | awk '$2==".gnu.linkonce.this_module"{print $6}')
TNEW=$(readelf -SW "${WD}/drivers/gpu/drm/rockchip/rockchipdrm.ko" | awk '$2==".gnu.linkonce.this_module"{print $6}')
rm -f /tmp/rockchip-shipped.ko
if [ -z "${TSHIP}" ] || [ -z "${TNEW}" ]; then
    echo "FATAL: could not determine struct module sizes (shipped=${TSHIP} rebuilt=${TNEW})"
    exit 1
fi
if [ "${TNEW}" != "${TSHIP}" ]; then
    echo "FATAL: struct module size mismatch (shipped ${TSHIP} vs rebuilt ${TNEW}); missing build tools (pahole) or config drift"
    exit 1
fi

DST=$(find /usr/lib/modules/${REL} -name 'rockchipdrm.ko*')
xz -f --check=crc32 --lzma2=dict=1MiB -c "${WD}/drivers/gpu/drm/rockchip/rockchipdrm.ko" > "${DST}"
depmod -a "${REL}"

rm -rf "${WD}"
if [ -n "${CROSS_COMPILE_ARGS}" ]; then
    dnf -y remove kernel-devel gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu
else
    dnf -y remove kernel-devel gcc dwarves
fi
echo "rockchipdrm.ko rebuilt with VOP2 max_output 7680x4320"
