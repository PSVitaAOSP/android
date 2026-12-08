#!/bin/bash
# Build the native linux-arm64 host tools that LineageOS 15.1 normally takes
# from its linux-x86 prebuilts, and install them next to them in the tree:
#
#   prebuilts/go/linux-arm64                      Go 1.8.7 built from source (GOROOT_FINAL
#                                                 ./prebuilts/go/linux-arm64, like AOSP's)
#   prebuilts/build-tools/linux-arm64/bin         ckati, makeparallel, ninja (Android fork), acp,
#                                                 ijar, ziptime
#   prebuilts/misc/linux-arm64/{bison,flex,...}   bison 2.7 (external/bison),
#                                                 flex 2.5.39, relocation_packer, lz4,
#                                                 dtc, yasm
#   prebuilts/gcc/linux-arm64/host/aarch64-linux-gnu-compat/include
#                                                 stdatomic.h and xlocale.h, as in the
#                                                 x86 host's glibc 2.15 sysroot
#   prebuilts/clang/host/linux-arm64/clang-4053586, clang-3289846
#                                                 the exact 8.1 clang (5.0.300080) and
#                                                 RenderScript clang (3.8.275480),
#                                                 rebuilt from its repo.prop
#                                                 revisions; target runtime libs and
#                                                 headers copied from linux-x86
#   prebuilts/gcc/linux-arm64/arm/arm-linux-androideabi-4.9
#                                                 binutils 2.25 and gcc 4.9 (compiler
#                                                 only) from toolchain/{binutils,gcc}
#                                                 at the prebuilt's repo.prop revisions,
#                                                 built for arm-linux-androideabi;
#                                                 target libgcc & co. copied from
#                                                 linux-x86
#
# Run inside the build container from the top of the tree:
#   .repo/manifests/build-env/run.sh .repo/manifests/build-env/setup-host-tools.sh [step...]
# Steps: go buildtools misc compat clang rsclang binutils gcc (default: all). Each step is
# idempotent and skips work whose output already exists (FORCE=1 redoes it).
set -euo pipefail

TOP="$(pwd)"
[ -f build/make/core/envsetup.mk ] || { echo "run from the top of the tree" >&2; exit 1; }
[ "$(uname -m)" = aarch64 ] || { echo "this is for aarch64 hosts" >&2; exit 1; }
WORK="${HOSTTOOLS_WORK:-$HOME/hosttools-work}"   # sources + build dirs; must be outside the tree (kati scans it)
JOBS="${JOBS:-$(nproc)}"
mkdir -p "$WORK/src"

have() { [ -z "${FORCE:-}" ] && [ -e "$1" ]; }

fetch_rev() {  # fetch_rev <googlesource project> <sha> <dir>
	local proj="$1" rev="$2" dir="$3"
	[ -e "$dir/.git/FETCH_HEAD" ] && return 0
	rm -rf "$dir"; git init -q "$dir"
	git -C "$dir" fetch -q --depth 1 "https://android.googlesource.com/$proj" "$rev"
	git -C "$dir" checkout -q FETCH_HEAD
}

GO_VERSION=1.8.7   # the linux-x86 prebuilt is go1.8; blueprint's gotestmain
                   # doesn't build against Go >= 1.10's testing.testDeps
GO_SRC_SHA256=5911e751807eebbc1980dad4305ef5492b96d6cd720bf93cbcefa86e1c195f9e   # go1.8.7.src.tar.gz, from go.dev/dl
step_go() {
	# Built from source like AOSP's prebuilts/go/linux-x86: with the relative
	# GOROOT_FINAL ./prebuilts/go/<tag>, which soong's bootstrap relies on
	# (runtime.GOROOT() in minibp/soong_build must resolve inside the tree).
	# Bootstrapped with the container's Go 1.10.
	local dst=prebuilts/go/linux-arm64
	have "$dst/bin/go" && return 0
	local tgz="$WORK/go$GO_VERSION.src.tar.gz"
	[ -e "$tgz" ] || curl -sfL -o "$tgz" "https://dl.google.com/go/go$GO_VERSION.src.tar.gz"
	echo "$GO_SRC_SHA256  $tgz" | sha256sum -c -
	rm -rf "$dst" "$WORK/go"; tar -xzf "$tgz" -C "$WORK"
	(cd "$WORK/go/src" && GOROOT_BOOTSTRAP=/usr/lib/go-1.10 \
		GOROOT_FINAL=./$dst ./make.bash)
	rm -rf "$WORK/go/pkg/bootstrap" "$WORK/go/pkg/obj"
	mv "$WORK/go" "$dst"
	GOROOT="$TOP/$dst" "$dst/bin/go" version
}

step_buildtools() {
	local dst=prebuilts/build-tools/linux-arm64/bin
	mkdir -p "$dst"
	if ! have "$dst/ckati"; then
		rm -rf "$WORK/kati"; cp -a build/kati "$WORK/kati"
		make -C "$WORK/kati" -j"$JOBS" ckati
		cp "$WORK/kati/ckati" "$dst/"
	fi
	if ! have "$dst/makeparallel"; then
		g++ -O2 -std=c++11 -Wall -o "$dst/makeparallel" \
			build/make/tools/makeparallel/makeparallel.cpp
	fi
	if ! have "$dst/ninja"; then
		# Android's ninja fork (multiple outputs with depslog, which soong's
		# build.ninja uses), at the revision prebuilts/build-tools/manifest.xml
		# records for the linux-x86 binary
		fetch_rev platform/external/ninja 56edb97d6c1aedac499580e3e9b06059690f13c8 "$WORK/src/ninja"
		(cd "$WORK/src/ninja" && python3 ./configure.py --bootstrap)
		cp "$WORK/src/ninja/ninja" "$dst/ninja"
	fi
	if ! have "$dst/acp"; then
		gcc -O2 -o "$dst/acp" -Ibuild/make/tools/libhost/include \
			build/make/tools/acp/acp.c build/make/tools/libhost/CopyFile.c
	fi
	if ! have "$dst/ziptime"; then
		g++ -O2 -o "$dst/ziptime" build/make/tools/ziptime/*.cpp
	fi
	if ! have "$dst/ijar"; then
		g++ -O2 -o "$dst/ijar" build/make/tools/ijar/{classfile,ijar,zip}.cc -lz
	fi
	ls -la "$dst"
}

step_misc() {
	local m=prebuilts/misc/linux-arm64
	mkdir -p "$m"
	if ! have "$m/flex/flex-2.5.39"; then
		rm -rf "$WORK/flex"; mkdir -p "$WORK/flex"
		tar -xzf prebuilts/misc/linux-x86/flex/flex-2.5.39.tar.gz -C "$WORK/flex"
		(cd "$WORK/flex/flex-2.5.39" && ./configure -q --disable-nls && make -j"$JOBS")
		mkdir -p "$m/flex"; cp "$WORK/flex/flex-2.5.39/flex" "$m/flex/flex-2.5.39"
	fi
	if ! have "$m/bison/bison"; then
		# external/bison is GNU bison 2.7 (the version of the x86 prebuilt).
		# Like the prebuilt, it finds its m4 skeletons in the relative
		# pkgdatadir external/bison/data (the build runs it from the top of
		# the tree and doesn't set BISON_PKGDATADIR).
		rm -rf "$WORK/bison"; cp -a external/bison "$WORK/bison"
		(cd "$WORK/bison" && ./configure -q --disable-nls \
		 && make -j"$JOBS" -C lib pkgdatadir=external/bison/data \
		 && make -j"$JOBS" -C src bison pkgdatadir=external/bison/data)
		mkdir -p "$m/bison"; cp "$WORK/bison/src/bison" "$m/bison/bison"
	fi
	if ! have "$m/relocation_packer/relocation_packer"; then
		# bionic/tools/relocation_packer, against the container's elfutils libelf
		local r=bionic/tools/relocation_packer/src
		mkdir -p "$m/relocation_packer"
		g++ -O2 -std=gnu++14 -Isystem/core/base/include -o "$m/relocation_packer/relocation_packer" \
			$r/debug.cc $r/delta_encoder.cc $r/elf_file.cc $r/packer.cc $r/sleb128.cc $r/main.cc \
			-static-libstdc++ -Wl,-Bstatic -lelf -lz -Wl,-Bdynamic
	fi
	mkdir -p "$m/lz4" "$m/dtc" "$m/yasm"
	have "$m/lz4/lz4" || cp /usr/bin/lz4 "$m/lz4/lz4"
	have "$m/dtc/dtc" || cp /usr/bin/dtc "$m/dtc/dtc"
	have "$m/yasm/yasm" || cp /usr/bin/yasm "$m/yasm/yasm"
}

# build_clang <prebuilt name> <external/llvm rev> <external/clang rev> <version> <tools...>
# Rebuilds one of the linux-x86 clang prebuilts natively from the revisions in
# its repo.prop, and completes it with the arch independent parts (target
# runtime libraries, headers, sanitizer scripts, licences) of the x86 one.
# <version> is the prebuilt's (lib64/clang/<version>): CMake's default
# major.minor can differ from what AOSP's Android.mk build used.
# EXTRA_REV=<external/clang-tools-extra rev> adds clang-tools-extra (clang-tidy).
build_clang() {
	local ver="$1" llvm_rev="$2" clang_rev="$3" version="$4"; shift 4
	local x86=prebuilts/clang/host/linux-x86/$ver
	local dst=prebuilts/clang/host/linux-arm64/$ver
	local t missing=
	for t in clang "$@"; do have "$dst/bin/$t" || missing=1; done
	[ -z "$missing" ] && return 0
	local src="$WORK/src/$ver" bld="$WORK/$ver-build"
	fetch_rev platform/external/llvm "$llvm_rev" "$src/llvm"
	fetch_rev platform/external/clang "$clang_rev" "$src/clang"
	ln -sfn "$src/clang" "$src/llvm/tools/clang"
	if [ -n "${EXTRA_REV:-}" ]; then
		fetch_rev platform/external/clang-tools-extra "$EXTRA_REV" "$src/clang-tools-extra"
		ln -sfn "$src/clang-tools-extra" "$src/clang/tools/extra"
	fi
	mkdir -p "$bld"
	(cd "$bld" && cmake -G Ninja "$src/llvm" \
		-DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_INSTALL_PREFIX="$TOP/$dst" \
		-DLLVM_TARGETS_TO_BUILD="ARM;AArch64;X86" \
		-DLLVM_VERSION_MAJOR="${version%%.*}" \
		-DLLVM_VERSION_MINOR="$(echo "$version" | cut -d. -f2)" \
		-DLLVM_VERSION_PATCH="${version##*.}" -DLLVM_VERSION_SUFFIX= \
		-DLLVM_LIBDIR_SUFFIX=64 \
		-DLLVM_ENABLE_ASSERTIONS=OFF -DLLVM_INCLUDE_TESTS=OFF \
		-DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_DOCS=OFF \
		-DLLVM_ENABLE_TERMINFO=OFF -DLLVM_ENABLE_LIBXML2=OFF \
		-DLLVM_PARALLEL_LINK_JOBS=4 \
		-DCLANG_VENDOR=Android \
		-DCMAKE_C_FLAGS="-w" -DCMAKE_CXX_FLAGS="-w")
	ninja -C "$bld" -j"$JOBS" clang "$@"
	rm -rf "$dst"; mkdir -p "$dst/bin"
	for t in clang "$@"; do
		cp "$bld/bin/$t" "$dst/bin/"
	done
	ln -s clang "$dst/bin/clang++"
	cp -a "$x86/lib64" "$dst/" ; rm -f "$dst"/lib64/*.so
	cp -a "$x86/prebuilt_include" "$x86/include" "$x86/AndroidVersion.txt" "$x86/NOTICE" \
		"$x86"/MODULE_LICENSE_* "$dst/" 2>/dev/null || true
	cp -a "$x86/bin/asan_device_setup" "$dst/bin/" 2>/dev/null || true
	for t in arm64-v8a armeabi armeabi-v7a armeabi-v7a-hard mips mips64 x86 x86_64; do
		[ -e "$x86/bin/$t" ] && cp -a "$x86/bin/$t" "$dst/bin/"
	done
	# Headers from this build win over the copied ones (same revision)
	cp -a "$bld/lib64/clang/$version/include/." "$dst/lib64/clang/$version/include/"
	"$dst/bin/clang" --version
}

step_clang() {
	# The 8.1 clang (5.0.300080)
	EXTRA_REV=8ea4f8e13710fe1536a0d1647cf48193bd815ab2 \
	build_clang clang-4053586 40629e6d4dbbaa22cf42174790b45a8075ed3971 \
		d3aef9bb1abef05fe425b86e8023214d39fe6acd 5.0.300080 \
		clang-format clang-tidy llvm-ar llvm-as llvm-dis llvm-link llvm-profdata \
		llvm-symbolizer
}

step_rsclang() {
	# RenderScript's clang (3.8.275480, cc/config RSClangVersion): libclcore
	# & co. are compiled and linked as bitcode with it
	build_clang clang-3289846 257ad9df16093b262075f041b6740e1a94eef8ac \
		ac9cc4764cf47a6c3f031687d8592e080c9f5001 3.8.275480 \
		llvm-as llvm-dis llvm-link
}

step_compat() {
	# Headers the x86 host's glibc 2.15 sysroot carries and the container's
	# glibc 2.27 doesn't (soong's arm64 host toolchain adds this dir with
	# -isystem, see build/soong/cc/config/arm64_linux_host.go): the
	# libc++-aware stdatomic.h (arch independent, copied), xlocale.h,
	# which glibc 2.26 dropped in favour of <locale.h>, the pre-2.26
	# ucontext struct tag and warning-free _BSD_SOURCE.
	local x86=prebuilts/gcc/linux-x86/host/x86_64-linux-glibc2.15-4.8/sysroot/usr/include
	local dst=prebuilts/gcc/linux-arm64/host/aarch64-linux-gnu-compat/include
	have "$dst/.v2" && return 0
	mkdir -p "$dst/sys"
	cp "$x86/stdatomic.h" "$dst/"
	cat > "$dst/xlocale.h" <<-'XEOF'
	/* glibc < 2.26 compatibility: xlocale.h's locale_t & co. are in locale.h */
	#ifndef _XLOCALE_H
	#define _XLOCALE_H 1
	#include <locale.h>
	#endif
	XEOF
	# glibc 2.26 renamed struct ucontext to struct ucontext_t; 8.1 code
	# forward declares `struct ucontext; typedef ucontext ucontext_t;`
	cat > "$dst/sys/ucontext.h" <<-'XEOF'
	/* glibc < 2.26 compatibility: ucontext_t's struct tag is ucontext */
	#ifndef _COMPAT_SYS_UCONTEXT_H
	#define _COMPAT_SYS_UCONTEXT_H 1
	#define ucontext_t ucontext
	#include_next <sys/ucontext.h>
	#undef ucontext_t
	typedef struct ucontext ucontext_t;
	/* and it came with <signal.h> (siginfo_t, struct sigaction) */
	#include <signal.h>
	#endif
	XEOF
	# glibc >= 2.20 #warns about _BSD_SOURCE/_SVID_SOURCE (-Werror in host
	# code like libevent); before, they simply meant _DEFAULT_SOURCE.
	cat > "$dst/features.h" <<-'XEOF'
	/* glibc < 2.20 compatibility: _BSD_SOURCE/_SVID_SOURCE without a warning */
	#if (defined _BSD_SOURCE || defined _SVID_SOURCE) && !defined _DEFAULT_SOURCE
	# define _DEFAULT_SOURCE 1
	#endif
	#include_next <features.h>
	XEOF
	touch "$dst/.v2"
}

# toolchain/* revisions from prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9/repo.prop
BINUTILS_REV=f3d35cf659b876b829bbc7cdb6f8e14ece5b1b37
GCC_REV=fe948798823b679925aed6b60efec51b9af7dd09
step_binutils() {
	local x86=prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9
	local dst=prebuilts/gcc/linux-arm64/arm/arm-linux-androideabi-4.9
	have "$dst/bin/arm-linux-androideabi-ld.gold" && return 0
	fetch_rev toolchain/binutils $BINUTILS_REV "$WORK/src/binutils"
	local srcdir; srcdir="$(ls -d "$WORK"/src/binutils/binutils-2.2* | sort | tail -1)"
	rm -rf "$WORK/binutils-build"; mkdir -p "$WORK/binutils-build"
	(cd "$WORK/binutils-build" && "$srcdir/configure" \
		--target=arm-linux-androideabi --prefix="$TOP/$dst" \
		--enable-gold=default --enable-plugins --enable-threads \
		--disable-nls --disable-werror --disable-gdb --disable-sim \
		--with-sysroot=/ --program-prefix=arm-linux-androideabi- \
		CFLAGS="-O2 -w" CXXFLAGS="-O2 -w -std=gnu++98" \
	 && make -j"$JOBS" && make install)
	# Target-side (arch independent) pieces of the gcc prebuilt: libgcc,
	# crt objects, gcc's own headers, libatomic etc.
	cp -an "$x86/lib" "$x86/lib64" "$dst/" 2>/dev/null || true
	mkdir -p "$dst/arm-linux-androideabi"
	cp -an "$x86/arm-linux-androideabi/lib" "$dst/arm-linux-androideabi/" 2>/dev/null || true
	cp -an "$x86/arm-linux-androideabi/include" "$dst/arm-linux-androideabi/" 2>/dev/null || true
	# The kernel-prefixed names the prebuilt carries (CROSS_COMPILE=arm-linux-androidkernel-)
	local t
	for t in ar as ld nm objcopy objdump readelf size strip; do
		ln -sf "arm-linux-androideabi-$t" "$dst/bin/arm-linux-androidkernel-$t"
	done
	# gold is the default ld, like in the prebuilt
	"$dst/bin/arm-linux-androideabi-ld" --version | head -1
}

step_gcc() {
	# Only the compiler proper (all-gcc): libgcc, libatomic & co. are target
	# code and come from linux-x86 (step_binutils). Configured like the
	# prebuilt (see `strings bin/arm-linux-androideabi-gcc`), minus graphite,
	# whose cloog/isl/ppl nothing in the 8.1 build uses; gmp/mpfr/mpc are the
	# container's. Needs step_binutils first (same prefix).
	local dst=prebuilts/gcc/linux-arm64/arm/arm-linux-androideabi-4.9
	have "$dst/bin/arm-linux-androideabi-gcc" && return 0
	[ -x "$dst/bin/arm-linux-androideabi-as" ] || { echo "run step binutils first" >&2; exit 1; }
	fetch_rev toolchain/gcc $GCC_REV "$WORK/src/gcc"
	rm -rf "$WORK/gcc-build"; mkdir -p "$WORK/gcc-build" "$WORK/gcc-sysroot/usr/include"
	# The build always passes --sysroot, so the configured one needn't exist;
	# fixincludes runs against an empty build sysroot and the prebuilt's
	# include-fixed is restored afterwards.
	(cd "$WORK/gcc-build" && "$WORK/src/gcc/gcc-4.9/configure" \
		--target=arm-linux-androideabi --prefix="$TOP/$dst" \
		--with-sysroot="$TOP/$dst/sysroot" \
		--with-build-sysroot="$WORK/gcc-sysroot" \
		--with-gxx-include-dir="$TOP/$dst/include/c++/4.9.x" \
		--with-gnu-as --with-gnu-ld --enable-languages=c,c++ \
		--disable-libssp --enable-threads --disable-nls --disable-libmudflap \
		--disable-libgomp --disable-libstdc__-v3 --disable-sjlj-exceptions \
		--disable-shared --disable-tls --disable-libitm --with-float=soft \
		--with-fpu=vfp --with-arch=armv5te --enable-target-optspace \
		--enable-bionic-libs --enable-libatomic-ifuncs=no --enable-initfini-array \
		--with-bugurl=http://source.android.com/source/report-bugs.html \
		--disable-bootstrap --enable-plugins --enable-gnu-indirect-function \
		--disable-libsanitizer --enable-eh-frame-hdr-for-static \
		--without-isl --without-cloog --disable-graphite \
		--program-transform-name='s&^&arm-linux-androideabi-&' \
		CFLAGS="-O2 -w" CXXFLAGS="-O2 -w -std=gnu++98 -fpermissive" \
	 && make -j"$JOBS" all-gcc && make install-gcc)
	local x86=prebuilts/gcc/linux-x86/arm/arm-linux-androideabi-4.9
	cp -a "$x86/lib/gcc/arm-linux-androideabi/4.9.x/include-fixed/." \
		"$dst/lib/gcc/arm-linux-androideabi/4.9.x/include-fixed/"
	local t
	for t in cpp gcc; do
		ln -sf "arm-linux-androideabi-$t" "$dst/bin/arm-linux-androidkernel-$t"
	done
	ln -sf arm-linux-androideabi-gcc "$dst/bin/arm-linux-androideabi-gcc-4.9"
	"$dst/bin/arm-linux-androideabi-gcc" --version | head -1
}

steps=("$@")
[ ${#steps[@]} -eq 0 ] && steps=(go buildtools misc compat clang rsclang binutils gcc)
for s in "${steps[@]}"; do
	echo "=== $s"
	"step_$s"
done
