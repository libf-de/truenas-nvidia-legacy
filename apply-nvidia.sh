#!/usr/bin/env bash
# Swap TrueNAS' shipped nvidia sysext for the proprietary-flavour build.
# Usage: ./apply-nvidia.sh [/path/to/nvidia.raw]   (default: out/nvidia.raw next to this script)
#
# Before anything is touched, the raw is checked against the running kernel and
# the driver version of the stock raw it replaces. On a mismatch — typically
# right after a TrueNAS update — it is rebuilt from inputs taken off this box
# (stock raw, kernel headers, in-tree modules), provided this script sits in a
# checkout of the repo and docker with buildx works here. Otherwise the inputs
# are packed up for a build elsewhere and the system is left as it is.
set -euo pipefail

REPO=$(cd "$(dirname "$0")" && pwd)
SRC="${1:-$REPO/out/nvidia.raw}"
DST=/usr/share/truenas/sysext-extensions/nvidia.raw
HDRS=/usr/src/linux-headers-truenas-production-amd64
KREL=$(uname -r)
[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }

POOL=$(grep -m1 '^boot-pool/ROOT/.*/usr$' <<< "$(zfs list -H -o name)")
[[ -n $POOL ]] || { echo "could not find /usr dataset"; exit 1; }
echo "dataset: $POOL"

# The stock raw is the build input. Once installed it is kept as .orig; in a
# fresh boot environment (i.e. right after an update) $DST is still the stock one.
STOCK=$DST.orig
[[ -f $STOCK ]] || STOCK=$DST

MNT=$(mktemp -d)
trap 'umount "$MNT" 2>/dev/null; rmdir "$MNT"' EXIT

# Prints "<kernel release> <driver version> <license>" of the nvidia.ko in a raw.
raw_info() {
  mount -t squashfs -o loop,ro "$1" "$MNT" || return 1
  local ko
  ko=$(find "$MNT/usr/lib/modules" -name 'nvidia.ko*' 2>/dev/null | head -1)
  [[ -z $ko ]] || echo "$(modinfo -F vermagic "$ko" | cut -d' ' -f1)" \
                       "$(modinfo -F version "$ko")" "$(modinfo -F license "$ko")"
  umount "$MNT"
}

read -r STOCK_K STOCK_V STOCK_L <<< "$(raw_info "$STOCK")"
echo "kernel: $KREL, stock raw: driver ${STOCK_V:-?} for kernel ${STOCK_K:-?}"
if [[ $STOCK_L == NVIDIA ]]; then
  # $DST was overwritten without a .orig being kept, so it is one of ours.
  echo "WARN: $STOCK is a proprietary build, not the stock raw — driver check skipped"
  STOCK= STOCK_V=
fi
# The rebuild follows the stock driver version, and 580 is the last branch for
# Maxwell/Pascal/Volta.
if [[ -n $STOCK_V ]] && (( ${STOCK_V%%.*} >= 590 )); then
  echo "WARN: stock driver $STOCK_V is past the 580 branch — no Maxwell/Pascal/Volta support"
fi

# Succeeds when $SRC can be installed as it is; otherwise says why not.
src_ok() {
  [[ -f $SRC ]] || { echo "  $SRC does not exist"; return 1; }
  local k v l ok=0
  read -r k v l <<< "$(raw_info "$SRC")"
  [[ $l == NVIDIA ]] || { echo "  $SRC carries no proprietary nvidia.ko"; return 1; }
  [[ $k == "$KREL" ]] || { echo "  its modules are built for kernel $k"; ok=1; }
  # An old build over a newer stock raw would roll the driver userland back.
  [[ -z $STOCK_V || $v == "$STOCK_V" ]] || { echo "  it is driver $v, the stock raw ships $STOCK_V"; ok=1; }
  return $ok
}

# Builds in the checkout this script lives in; standalone, only stages there.
BUILD_DIR=$REPO
[[ -f $REPO/Dockerfile ]] || BUILD_DIR=/tmp/nvidia-legacy-build

can_build() {
  [[ -f $BUILD_DIR/Dockerfile && -x $BUILD_DIR/build.sh ]] \
    && docker info >/dev/null 2>&1 \
    && docker buildx version >/dev/null 2>&1   # the Dockerfile's heredocs need BuildKit
}

# Called as `rebuild || ...`, so set -e is off in here — every step checks itself.
rebuild() {
  echo "== staging build inputs in $BUILD_DIR"
  # TrueNAS ships the kernel headers in its base image but only publishes the
  # .debs for some releases, so take headers and in-tree modules off this box.
  [[ -f $HDRS/include/config/kernel.release \
     && $(<"$HDRS/include/config/kernel.release") == "$KREL" ]] \
    || { echo "no kernel headers for $KREL under $HDRS"; return 1; }
  mkdir -p "$BUILD_DIR/orig" || return 1
  if [[ -n $STOCK ]]; then cp "$STOCK" "$BUILD_DIR/orig/nvidia.raw" || return 1; fi
  [[ -f $BUILD_DIR/orig/nvidia.raw ]] || { echo "no stock raw to build from"; return 1; }
  # One tarball rather than a directory: the module tree carries absolute
  # symlinks (build -> /usr/src/...) that BuildKit fails on in a build context.
  rm -rf "$BUILD_DIR/kernel-local" "$BUILD_DIR/kernel-local.tar"
  local paths=("${HDRS#/}" "usr/lib/modules/$KREL") real
  real=$(readlink -f "$HDRS")
  # Should the headers dir be a symlink, ship what it points at as well.
  [[ $real == "$HDRS" ]] || paths=("${real#/}" "${paths[@]}")
  # Leave out the nvidia modules a merged sysext overlays onto the tree.
  tar -C / --exclude='nvidia*.ko*' -cf "$BUILD_DIR/kernel-local.tar" "${paths[@]}" || return 1

  local vars=(KERNEL_RELEASE="$KREL" CTK_FALLBACK=0)
  [[ -z $STOCK_V ]] || vars+=(NVIDIA_DRIVER_VERSION="$STOCK_V")

  if ! can_build; then
    tar -C "$BUILD_DIR" -czf /tmp/nvidia-legacy-inputs.tar.gz orig kernel-local.tar || return 1
    cat <<EOF
cannot build here: needs Dockerfile + build.sh next to this script, and docker
with buildx. Build inputs packed into /tmp/nvidia-legacy-inputs.tar.gz — in a
checkout on a machine with docker:

  scp root@<nas>:/tmp/nvidia-legacy-inputs.tar.gz . && tar -xzf nvidia-legacy-inputs.tar.gz
  ${vars[*]} ./build.sh

then copy out/nvidia.raw over and re-run this script with it.
EOF
    return 1
  fi

  echo "== rebuilding: ${vars[*]}"
  env "${vars[@]}" "$BUILD_DIR/build.sh" || { echo "build failed"; return 1; }
  SRC=$BUILD_DIR/out/nvidia.raw
}

echo "== checking $SRC"
if ! src_ok; then
  echo "== rebuild needed"
  rebuild || { echo "nothing changed on the system."; exit 1; }
  src_ok || { echo "the rebuilt raw still does not match — nothing changed on the system."; exit 1; }
fi
rmdir "$MNT"
trap - EXIT
echo "using $SRC"

echo "== unmerging sysexts"
systemd-sysext unmerge
findmnt -no FSTYPE /usr | grep -qx zfs || {
  echo "/usr still not plain zfs:"; findmnt /usr; exit 1; }

echo "== unloading nvidia modules"
for m in nvidia_drm nvidia_modeset nvidia_uvm nvidia; do
  if lsmod | grep -q "^$m "; then rmmod "$m"; fi
done

SNAP="$POOL@pre-nvidia-legacy-$(date +%Y%m%d-%H%M%S)"
echo "== snapshot $SNAP"
zfs snapshot "$SNAP"

# Newer releases mount /usr with an explicit `-o ro`, which shows up as a
# "temporary" readonly value and wins over the property — so flipping the
# property alone leaves the live mount read-only. Remount as well.
restore_ro() {
  zfs set readonly=on "$POOL" || true
  mount -o remount,ro /usr || true
}
trap restore_ro EXIT

echo "== installing"
zfs set readonly=off "$POOL"
mount -o remount,rw /usr
touch /usr/.nvidia-legacy-rw-test 2>/dev/null && rm -f /usr/.nvidia-legacy-rw-test || {
  echo "/usr still read-only:"; findmnt /usr; zfs get readonly "$POOL"; exit 1; }
[[ -f $DST.orig ]] || cp -a "$DST" "$DST.orig"   # keep the stock one, once
cp "$SRC" "$DST"
restore_ro
trap - EXIT

echo "== merging + reloading"
systemd-sysext merge
ldconfig                       # /etc/ld.so.cache is not covered by the sysext
systemctl daemon-reload        # pick up nvidia-legacy-modules.service

# multi-user.target is long since active, so the .wants symlink the sysext ships
# only takes effect on the next boot — start it by hand now.
echo "== loading modules + creating device nodes"
systemctl start nvidia-legacy-modules.service || {
  echo "unit failed:"; systemctl status --no-pager -l nvidia-legacy-modules.service
  # nvidia-modprobe fails silently; modprobe and the kernel log say why.
  echo "-- modprobe -v nvidia"; modprobe -v nvidia || true
  echo "-- kernel log"; dmesg | grep -i -e nvrm -e nvidia | tail -n 15 || true
  exit 1; }

nvidia-smi

echo "== checking Vulkan prerequisites"
# The NVIDIA Vulkan ICD does not initialise without nvidia-modeset.
lsmod | grep -q '^nvidia_modeset ' \
  || echo "WARN: nvidia_modeset not loaded — Vulkan will fail to initialise"
for n in /dev/nvidiactl /dev/nvidia0 /dev/nvidia-modeset; do
  [[ -e $n ]] || echo "WARN: $n missing"
done
[[ -f /usr/share/vulkan/icd.d/nvidia_icd.json ]] \
  || echo "WARN: /usr/share/vulkan/icd.d/nvidia_icd.json missing"
# libnvidia-container resolves what to bind-mount into a container out of the
# host ldcache, so a library missing here is invisible to GPU containers.
for l in libGLX_nvidia.so.0 libnvidia-glvkspirv.so libnvidia-glcore.so; do
  ldconfig -p | grep -q "$l" || echo "WARN: $l not in the ldcache"
done

# dockerd execs the hook by name; if it isn't on PATH every `--gpus` container
# fails with: exec: "nvidia-container-runtime-hook": executable file not found in $PATH
for b in nvidia-container-runtime-hook nvidia-container-runtime nvidia-ctk nvidia-container-cli; do
  command -v "$b" >/dev/null || echo "WARN: $b not on PATH after merge"
done
[[ -f /etc/nvidia-container-runtime/config.toml ]] \
  || echo "WARN: /etc/nvidia-container-runtime/config.toml missing (a sysext cannot ship /etc) — run: nvidia-ctk config default --output /etc/nvidia-container-runtime/config.toml"

echo
echo "done. rollback: zfs rollback $SNAP  (after systemd-sysext unmerge)"
echo "restart your GPU containers now."
echo "for Vulkan in a container, the GL/Vulkan libraries are only bind-mounted"
echo "when NVIDIA_DRIVER_CAPABILITIES includes 'graphics' (or is 'all')."
