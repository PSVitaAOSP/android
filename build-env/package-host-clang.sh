#!/bin/bash
# Package the build machine's own clang (Debian/Ubuntu /usr/lib/llvm-<N>) as a
# prebuilt that also runs inside the 18.04 build container:
#
#   android/build-env/package-host-clang.sh 21
#   -> prebuilts/clang/host/linux-arm64/clang-21-host
#
# Run it on the host, not in the container. Select it for the platform and
# the kernel with
#   LLVM_PREBUILTS_VERSION=clang-21-host LLVM_RELEASE_VERSION=21 \
#   VITA_KERNEL_CLANG_VERSION=clang-21-host
#
# The host clang needs the host's glibc (2.39 on Ubuntu 24.04) and the host's
# libstdc++/libxml2/libicu/..., which the container (glibc 2.27) doesn't
# have. So the prebuilt carries them in hostlibs/, together with the host's
# dynamic loader, and every executable's PT_INTERP is rewritten to that
# loader's absolute path (the tree is mounted at the same path in the
# container, see run.sh). RUNPATHs point at lib/ and hostlibs/. Nothing is
# set in the environment, so the tools clang runs (the container's ld.gold,
# as, ...) keep using the container's own libraries. The clang driver finds
# its resource dir (lib/clang/<N>) from /proc/self/exe as usual.
#
# Re-run it after moving the tree (the interpreter path is absolute) or after
# a host clang upgrade.
set -e
VER="${1:?usage: $0 <llvm major version, e.g. 21>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -n "${AOSP_TREE:-}" ]; then
	TREE="$AOSP_TREE"
elif [ -d "$HERE/../../.repo" ]; then
	TREE="$(cd "$HERE/../.." && pwd)"
elif [ -d "$HERE/../../../.repo" ]; then
	TREE="$(cd "$HERE/../../.." && pwd)"
else
	TREE="$PWD"
fi
SRC="/usr/lib/llvm-$VER"
DST="$TREE/prebuilts/clang/host/linux-arm64/clang-$VER-host"

[ -x "$SRC/bin/clang" ] || { echo "no $SRC/bin/clang (apt install clang-$VER)" >&2; exit 1; }

rm -rf "$DST"
mkdir -p "$DST/bin" "$DST/lib" "$DST/hostlibs"

# The driver, the tools soong/make may reference from the clang dir, and
# ld.lld plus the llvm binutils for the kernel (LLVM=<bin>/, see
# BoardConfig.mk). The platform links with the GCC 4.9 prebuilt's gold.
for b in clang clang++ "clang-$VER" clang-cpp llvm-ar llvm-as llvm-link \
	llvm-nm llvm-objcopy llvm-objdump llvm-readobj llvm-readelf llvm-strip \
	llvm-symbolizer llvm-dis ld.lld lld clang-tidy; do
	[ -e "$SRC/bin/$b" ] && cp -a "$SRC/bin/$b" "$DST/bin/"
done
# Shared libraries (dereferenced: Debian keeps them in /usr/lib/<triple>),
# LLVMgold.so, and the resource dir (headers, compiler-rt).
for l in "$SRC"/lib/*.so*; do
	cp -L "$l" "$DST/lib/"
done
cp -a "$SRC/lib/clang" "$DST/lib/"
# Debian's resource dir may symlink into /usr/lib/clang or /usr/include
find "$DST/lib/clang" -type l | while read -r s; do
	t="$(readlink -f "$s")"; rm "$s"; cp -a "$t" "$s"
done

is_elf() { [ "$(head -c4 "$1" 2>/dev/null)" = $'\x7fELF' ]; }

# The host libraries every packaged executable/library needs (ldd on the host
# resolves them; nothing from the llvm dir itself).
elfs=()
for f in "$DST"/bin/* "$DST"/lib/*.so*; do
	[ -L "$f" ] && continue
	is_elf "$f" && elfs+=("$f")
done
for f in "${elfs[@]}"; do
	LD_LIBRARY_PATH="$DST/lib" ldd "$f" | awk '/=> \//{print $3} /^\s*\/.*ld-linux/{print $1}'
done | sort -u | while read -r l; do
	case "$l" in "$DST"/*) continue;; esac
	cp -L "$l" "$DST/hostlibs/"
done
cp -L /lib/ld-linux-aarch64.so.1 "$DST/hostlibs/"

# patchelf from an Alpine container (the build container's 0.9 is too old for
# these binaries, and the host may not have it).
INTERP="$DST/hostlibs/ld-linux-aarch64.so.1"
docker run --rm -v "$DST:$DST" -e DST="$DST" -e INTERP="$INTERP" alpine sh -ec '
	apk add -q patchelf >/dev/null
	iself() { [ "$(head -c4 "$1" | od -An -c | tr -d " ")" = "177ELF" ]; }
	for f in "$DST"/bin/*; do
		[ -L "$f" ] && continue; iself "$f" || continue
		patchelf --set-interpreter "$INTERP" --set-rpath "\$ORIGIN/../lib:\$ORIGIN/../hostlibs" "$f"
	done
	for f in "$DST"/lib/*.so*; do
		[ -L "$f" ] && continue; iself "$f" || continue
		patchelf --set-rpath "\$ORIGIN:\$ORIGIN/../hostlibs" "$f"
	done
	# glibc itself resolves its own pieces; everything else in hostlibs
	# (libstdc++, libicuuc -> libicudata, ...) looks next to itself
	for f in "$DST"/hostlibs/*; do
		case "$(basename "$f")" in ld-linux*|libc.so*|libm.so*) continue;; esac
		patchelf --set-rpath "\$ORIGIN" "$f"
	done
	chown -R '"$(id -u):$(id -g)"' "$DST"
'

"$SRC/bin/clang" --version | head -1 > "$DST/HOST_CLANG_VERSION.txt"
echo "packaged from $SRC on $(date -u +%F) by $(basename "$0")" >> "$DST/HOST_CLANG_VERSION.txt"
echo "$DST: $("$DST/bin/clang" --version | head -1)"
