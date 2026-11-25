#!/bin/bash
# Build the pa1q XNU kernel, the payload the handoff branches into.
#
#   kernel/build.sh                  # into out/kernel/pa1q-kernel.macho
#   JOBS=8 kernel/build.sh
#
# Inputs, all overridable from the environment (the defaults are this bench):
#   UNIXNU_DIR        the UniXNU tools tree, cloned with its submodules
#                     (default: ~/pa1q-kernel-build/enc3l)
#   PA1Q_DEVICE       the pa1q board package, a schema-2 device repository
#                     (default: ~/pa1q-kernel-build/device; board.toml is the board)
#   UNIXNU_TOOLCHAIN  the Linux clang wrapper set built by NoNameBuilder/OneiOS
#                     (default: ~/oneios-s25/OneiOS/out/toolchain/unixnu)
#
# The board package pins the OS profile (iPadOS 17.7.11, the 13T's measured
# kernel line), the components (platform, display, touch, boot progress) and the
# kernel configuration (configs/pa1q_defconfig). The build is native-only,
# --skip-prelink: the first boot needs the kernel's own early code and the
# panel, touch and platform drivers, which are kernel archives; a prelinked
# kernel carrying Apple's kexts (APFS, IOKit, ...) is a later step.
#
# The build tree, the toolchain and the IPSW members it reads are not in this
# repository. The artifact and its record (window, hashes) are; they are the
# inputs of window/check-real.sh and of the phone's rehearsal:
#
#   pa1qgo --image out/kernel/pa1q-kernel.macho --adt adt/out/pa1q.adt
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
unixnu=${UNIXNU_DIR:-$HOME/pa1q-kernel-build/enc3l}
device=${PA1Q_DEVICE:-$HOME/pa1q-kernel-build/device}
toolchain=${UNIXNU_TOOLCHAIN:-$HOME/oneios-s25/OneiOS/out/toolchain/unixnu}
jobs=${JOBS:-$(nproc)}

die() { echo "kernel: $*" >&2; exit 1; }
[ -x "$unixnu/unixnu" ] || die "no UniXNU tools at $unixnu (set UNIXNU_DIR)"
[ -f "$device/board.toml" ] || die "no pa1q board package at $device (set PA1Q_DEVICE)"
grep -q '^name = "pa1q"' "$device/board.toml" || die "$device/board.toml is not the pa1q board"
[ -d "$toolchain/bin" ] || die "no Linux toolchain at $toolchain (set UNIXNU_TOOLCHAIN)"

export UNIXNU_TOOLCHAIN=$toolchain
# The wrapper's default target is the hosted tree's iOS 27; this kernel is the
# iPadOS 17.7.11 series (its Darwin and XNU versions come from the profile).
export ONEIOS_IOS_VERSION=17.0

# On Linux the display archive builder asks Homebrew for its LLVM prefix (a
# macOS layout) and the XNU scripts call xcrun, plutil, codesign and csh. The
# toolchain carries shims for the four; the brew answer is a three-line script,
# so out/ is not what the real Homebrew would say.
shim=$here/out/kernel/shim
mkdir -p "$shim"
cat > "$shim/brew" <<'EOF'
#!/bin/sh
[ "${1:-}" = --prefix ] && { echo /usr; exit 0; }
exit 1
EOF
chmod +x "$shim/brew"
export PATH=$shim:$toolchain/CommandLineTools/usr/bin:$toolchain/bin:/usr/local/bin:/usr/bin:/bin:$PATH

run_build() {
    if [ -x /usr/bin/xcrun ] && [ -x /usr/bin/plutil ] && [ -x /usr/bin/codesign ] && [ -x /bin/csh ]; then
        "$@"
        return
    fi
    command -v bwrap >/dev/null 2>&1 || die "missing bwrap for the toolchain shims"
    local binds=() name
    for name in xcrun plutil codesign csh; do
        [ -e "/usr/bin/$name" ] || binds+=(--ro-bind "$toolchain/usrbin/$name" "/usr/bin/$name")
    done
    bwrap --dev-bind / / --overlay-src /usr/bin --tmp-overlay /usr/bin "${binds[@]}" -- "$@"
}

# Keep the previous artifact until this build has produced a new one.
mkdir -p "$here/out/kernel"
previous=
if [ -f "$here/out/kernel/pa1q-kernel.macho" ]; then
    previous=$(sha256sum "$here/out/kernel/pa1q-kernel.macho" | cut -d' ' -f1)
fi

echo "kernel: building the pa1q board from $device with $jobs jobs"
cd "$unixnu"
run_build ./unixnu build kernel --skip-prelink -j "$jobs" -D "$device"

built=$(ls -t "$unixnu"/out/pa1q/*/*/kernel/kernel.macho 2>/dev/null | head -1 || true)
[ -n "$built" ] && [ -f "$built" ] || die "the build left no kernel.macho under $unixnu/out/pa1q"
cp "$built" "$here/out/kernel/pa1q-kernel.macho"
cp "${built%.macho}.json" "$here/out/kernel/pa1q-kernel.json"
sha=$(sha256sum "$here/out/kernel/pa1q-kernel.macho" | cut -d' ' -f1)
echo "kernel: $here/out/kernel/pa1q-kernel.macho ($(stat -c %s "$built") bytes, sha256 $sha)"
if [ -n "$previous" ] && [ "$previous" != "$sha" ]; then
    # XNU records the build clock in the image, so the same sources linked at another minute are another
    # hash. The size, the segments and the entry (window/check-real.sh) are what the handoff pins; a source
    # change that moves those is the one to notice.
    echo "kernel: the image changed ($previous -> $sha); a rebuild alone does that (the build clock is recorded)"
fi
grep -q '"mode": "native-only"' "$here/out/kernel/pa1q-kernel.json" \
    || echo "kernel: NOTE the record does not say native-only: check what was linked"

adt=${PA1Q_ADT:-$here/adt/out/pa1q.adt}
if [ -f "$adt" ]; then
    "$here/window/check-real.sh" "$here/out/kernel/pa1q-kernel.macho" "$adt"
else
    echo "kernel: no ADT at $adt (run adt/test.sh); then window/check-real.sh KERNEL ADT"
fi
