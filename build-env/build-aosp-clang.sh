#!/bin/bash
# Build AOSP's clang-r536225 (clang 19.0.1, the Android 16 toolchain) for a
# linux-arm64 host inside the 18.04 build container (glibc 2.27), and install
# it as prebuilts/clang/host/linux-arm64/clang-r536225:
#
#   .repo/manifests/build-env/run.sh .repo/manifests/build-env/build-aosp-clang.sh [step...]
#
# Steps (default: all, in this order; each skips work that is already done,
# FORCE=1 redoes it):
#   fetch     llvm-project at r536225's base revision and toolchain/llvm_android
#             at the revision prebuilts/clang/host/linux-x86/clang-r536225's
#             clang_source_info.md names; CMake 3.29 (the container's is 3.10,
#             LLVM 19 needs >= 3.20)
#   patch     apply llvm_android's patches/PATCHES.json entries whose
#             version_range covers 536225 (57 patches, the same list as
#             clang_source_info.md)
#   stage1    bootstrap clang + lld + host libc++ with the container's gcc 7.5
#   stage2    the toolchain, built by stage1 like llvm_android's Stage2Builder:
#             clang, lld, clang-tools-extra, the llvm binutils, libc++ linked
#             statically, host runtimes (compiler-rt, libc++, libc++abi,
#             libunwind), CLANG_DEFAULT_LINKER=lld
#   android   the arm-android target runtimes (builtins, asan,
#             ubsan_standalone, profile, ... and arm/libFuzzer.a), built by
#             stage2 against a sysroot of the 8.1 tree's bionic headers and
#             prebuilts/ndk/r11 android-21 stub libraries (API 21, like
#             llvm_android's arm config)
#   install   copy stage2 + android runtimes to the tree, add
#             AndroidVersion.txt, clang_source_info.md and the lib64 -> lib
#             symlink the 8.1 build system expects (lib64/clang/<ver>/...)
#
# Differences from AOSP's build (build.py on an x86 build server): no PGO,
# no BOLT, no ThinLTO, no MLGO models, no lldb/polly/bolt, no musl or
# Windows runtimes, only the arm-android target runtimes. The compiler
# itself is built from the same sources with the same patches.
set -euo pipefail

TOP="$(pwd)"
[ -f build/make/core/envsetup.mk ] || { echo "run from the top of the tree" >&2; exit 1; }
[ "$(uname -m)" = aarch64 ] || { echo "this is for aarch64 hosts" >&2; exit 1; }
WORK="${HOSTTOOLS_WORK:-$HOME/hosttools-work}"
JOBS="${JOBS:-8}"
LINK_JOBS="${LINK_JOBS:-2}"

NAME=clang-r536225
SVN=536225
PATCH_LEVEL=1                                          # android_version.py _patch_level
LLVM_SHA=fc57f88f007497a4ead0ec8607ac66e1847b02d6      # android_version.py _git_sha
LLVM_ANDROID_SHA=43ef7af1325b43e13d926d74a89741d4ace5fcf8
CMAKE_VER=3.29.6
CMAKE_SHA256=4d6b0a551db9da7a034a09372f716cf2094413d7fd8a787051854154b0b3b343

SRC="$WORK/src/$NAME"
LLVM="$SRC/llvm-project"
S1="$WORK/$NAME-stage1"
S1I="$WORK/$NAME-stage1-install"
S2="$WORK/$NAME-stage2"
S2I="$WORK/$NAME-stage2-install"
ART="$WORK/$NAME-android-arm"
DST="$TOP/prebuilts/clang/host/linux-arm64/$NAME"
CMAKE="$WORK/cmake-$CMAKE_VER/bin/cmake"
VER=19
# The container's ninja 1.8.2 is too old for LLVM 19's build.ninja (multiple
# outputs with depslog); Android's fork from setup-host-tools.sh handles it.
NINJA="$TOP/prebuilts/build-tools/linux-arm64/bin/ninja"

have() { [ -z "${FORCE:-}" ] && [ -e "$1" ]; }

step_fetch() {
	mkdir -p "$SRC"
	if ! have "$WORK/cmake-$CMAKE_VER/bin/cmake"; then
		local t="$WORK/cmake-$CMAKE_VER.tar.gz"
		curl -sfL -o "$t" "https://github.com/Kitware/CMake/releases/download/v$CMAKE_VER/cmake-$CMAKE_VER-linux-aarch64.tar.gz"
		echo "$CMAKE_SHA256  $t" | sha256sum -c -
		tar -xzf "$t" -C "$WORK"; mv "$WORK/cmake-$CMAKE_VER-linux-aarch64" "$WORK/cmake-$CMAKE_VER"; rm "$t"
	fi
	local p url sha
	for p in "llvm_android https://android.googlesource.com/toolchain/llvm_android $LLVM_ANDROID_SHA" \
		 "llvm-project https://github.com/llvm/llvm-project $LLVM_SHA"; do
		set -- $p
		have "$SRC/$1/.git/FETCH_HEAD" && continue
		rm -rf "$SRC/$1"; git init -q "$SRC/$1"
		git -C "$SRC/$1" fetch -q --depth 1 "$2" "$3"
		git -C "$SRC/$1" checkout -q FETCH_HEAD
	done
	grep -q "_svn_revision = 'r$SVN'" "$SRC/llvm_android/src/llvm_android/android_version.py"
	grep -q "_git_sha = '$LLVM_SHA'" "$SRC/llvm_android/src/llvm_android/android_version.py"
}

step_patch() {
	have "$SRC/patches.applied" && return 0
	python3 - "$SRC" "$SVN" <<-'EOF'
	import json, sys
	src, svn = sys.argv[1], int(sys.argv[2])
	sel = []
	for p in json.load(open(src + '/llvm_android/patches/PATCHES.json')):
	    vr = p.get('version_range', {})
	    lo, hi = vr.get('from') or 0, vr.get('until')
	    if lo <= svn and (hi is None or svn < hi) and 'android' in p.get('platforms', ['android']):
	        sel.append(p['rel_patch_path'])
	open(src + '/patches.list', 'w').write('\n'.join(sel) + '\n')
	EOF
	git -C "$LLVM" checkout -q -f FETCH_HEAD; git -C "$LLVM" clean -qfdx
	local p
	while read -r p; do
		# patch_manager.py falls back to `patch` too; three patches only
		# apply with offsets
		if ! git -C "$LLVM" apply -p1 "$SRC/llvm_android/patches/$p" 2>/dev/null; then
			patch -d "$LLVM" -p1 -s < "$SRC/llvm_android/patches/$p"
		fi
		echo "$p"
	done < "$SRC/patches.list" > "$SRC/patches.applied.tmp"
	mv "$SRC/patches.applied.tmp" "$SRC/patches.applied"
	echo "applied $(wc -l < "$SRC/patches.applied") patches"
}

common_defines=(
	-G Ninja -DCMAKE_MAKE_PROGRAM="$NINJA"
	-DCMAKE_BUILD_TYPE=Release
	-DLLVM_ENABLE_ASSERTIONS=OFF
	-DLLVM_ENABLE_TERMINFO=OFF
	-DLLVM_ENABLE_PLUGINS=OFF
	-DLLVM_ENABLE_LIBXML2=OFF
	-DLLVM_ENABLE_ZSTD=OFF
	-DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_DOCS=OFF
	-DLLVM_INCLUDE_BENCHMARKS=OFF
	-DLLVM_PARALLEL_LINK_JOBS="$LINK_JOBS"
	-DLLVM_VERSION_PATCH="$PATCH_LEVEL" -DLLVM_VERSION_SUFFIX=
	-DCMAKE_PLATFORM_NO_VERSIONED_SONAME=ON
	-DLIBCXXABI_USE_LLVM_UNWINDER=ON -DLIBCXXABI_ENABLE_STATIC_UNWINDER=ON
	-DCLANG_DEFAULT_LINKER=lld -DCLANG_DEFAULT_OBJCOPY=llvm-objcopy
)

step_stage1() {
	have "$S1I/bin/clang" && return 0
	rm -rf "$S1"; mkdir -p "$S1"
	"$CMAKE" -S "$LLVM/llvm" -B "$S1" "${common_defines[@]}" \
		-DCMAKE_C_COMPILER=gcc -DCMAKE_CXX_COMPILER=g++ \
		-DCMAKE_INSTALL_PREFIX="$S1I" \
		-DLLVM_TARGETS_TO_BUILD=AArch64 \
		-DLLVM_ENABLE_PROJECTS="clang;lld" \
		-DLLVM_ENABLE_RUNTIMES="libcxx;libcxxabi;libunwind" \
		-DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=ON \
		-DCLANG_ENABLE_ARCMT=OFF -DCLANG_ENABLE_STATIC_ANALYZER=OFF
	"$NINJA" -C "$S1" -j"$JOBS" install
}

step_stage2() {
	have "$S2I/bin/clang" && return 0
	rm -rf "$S2"; mkdir -p "$S2"
	local s1lib="$S1I/lib/aarch64-unknown-linux-gnu"
	# Stage2 links stage1's libc++ statically (LLVM_STATIC_LINK_CXX_STDLIB);
	# stage1's libc++.a carries libc++abi and libunwind for that
	# (LIBCXX_ENABLE_STATIC_ABI_LIBRARY, LIBCXXABI_ENABLE_STATIC_UNWINDER).
	# LD_LIBRARY_PATH: stage1's libc++.so for anything linked dynamically
	# against it during the build (llvm_android does the same)
	LD_LIBRARY_PATH="$s1lib" "$CMAKE" -S "$LLVM/llvm" -B "$S2" "${common_defines[@]}" \
		-DCMAKE_C_COMPILER="$S1I/bin/clang" -DCMAKE_CXX_COMPILER="$S1I/bin/clang++" \
		-DCMAKE_AR="$S1I/bin/llvm-ar" -DCMAKE_RANLIB="$S1I/bin/llvm-ranlib" \
		-DCMAKE_INSTALL_PREFIX="$S2I" \
		-DLLVM_USE_LINKER=lld \
		-DLLVM_ENABLE_LIBCXX=ON -DLLVM_STATIC_LINK_CXX_STDLIB=ON \
		-DCMAKE_EXE_LINKER_FLAGS="-L$s1lib -Wl,--icf=safe" \
		-DCMAKE_SHARED_LINKER_FLAGS="-L$s1lib -Wl,--icf=safe" \
		-DCMAKE_MODULE_LINKER_FLAGS="-L$s1lib -Wl,--icf=safe" \
		-DLLVM_TARGETS_TO_BUILD="AArch64;ARM;BPF;RISCV;WebAssembly;X86" \
		-DLLVM_ENABLE_PROJECTS="clang;clang-tools-extra;lld" \
		-DLLVM_ENABLE_RUNTIMES="compiler-rt;libcxx;libcxxabi;libunwind" \
		-DLLVM_BUILD_LLVM_DYLIB=ON \
		-DLLVM_BUILD_RUNTIME=ON \
		-DCOMPILER_RT_BUILD_LIBFUZZER=ON \
		-DCLANG_VENDOR="Android (vita linux-arm64 local build, based on r$SVN)" \
		-DCLANG_REPOSITORY_STRING="https://android.googlesource.com/toolchain/llvm-project" \
		-DBUG_REPORT_URL="https://github.com/android-ndk/ndk/issues"
	LD_LIBRARY_PATH="$s1lib" "$NINJA" -C "$S2" -j"$JOBS" install
}

# The API 21 arm sysroot the target runtimes are built against, from what
# the 8.1 tree has: bionic's headers laid out as its ndk_headers modules do
# (not run through versioner, which only adds availability guards),
# liblog's android/log.h, and the API 21 stub libraries and crt objects of
# prebuilts/ndk/r11 (the newest NDK in the tree that carries libraries).
SYSROOT="$WORK/$NAME-sysroot-arm21"
make_sysroot() {
	have "$SYSROOT/.done" && return 0
	rm -rf "$SYSROOT"; mkdir -p "$SYSROOT/usr/include/arm-linux-androideabi" "$SYSROOT/usr/lib"
	local b="$TOP/bionic/libc" i="$SYSROOT/usr/include"
	cp -a "$b/include/." "$i/"
	cp -a "$b/kernel/uapi/asm-generic" "$b/kernel/uapi/drm" "$b/kernel/uapi/linux" \
		"$b/kernel/uapi/misc" "$b/kernel/uapi/mtd" "$b/kernel/uapi/rdma" \
		"$b/kernel/uapi/scsi" "$b/kernel/uapi/sound" "$b/kernel/uapi/video" \
		"$b/kernel/uapi/xen" "$i/" 2>/dev/null || true
	cp -a "$b/kernel/android/uapi/linux/." "$i/linux/"
	cp -a "$b/kernel/uapi/asm-arm/." "$i/arm-linux-androideabi/"
	cp -a "$b/arch-arm/include/machine" "$i/"
	mkdir -p "$i/android"; cp "$TOP/system/core/liblog/include/android/log.h" "$i/android/"
	cp -a "$TOP/prebuilts/ndk/r11/platforms/android-21/arch-arm/usr/lib/." "$SYSROOT/usr/lib/"
	# An NDK sysroot names its NDK. libc++ (libFuzzer includes it) supplies
	# strtof_l and friends for API 21..25 only for NDK r16 and older, and
	# otherwise expects a platform build's libc to have them.
	printf '#pragma once\n#define __NDK_MAJOR__ 16\n#define __NDK_MINOR__ 0\n' \
		> "$SYSROOT/usr/include/android/ndk-version.h"
	touch "$SYSROOT/.done"
}

step_android() {
	have "$ART/.done" && return 0
	make_sysroot
	local cc="$S2I/bin/clang" triple=armv7a-linux-androideabi21
	local res; res="$("$cc" -print-resource-dir)"
	local flags="--target=$triple --sysroot=$SYSROOT -march=armv7-a -mthumb -mfloat-abi=softfp -mfpu=vfpv3-d16 -funwind-tables -fno-omit-frame-pointer"
	local common=(
		-G Ninja -DCMAKE_MAKE_PROGRAM="$NINJA"
		-DCMAKE_BUILD_TYPE=Release
		# CMAKE_SYSTEM_VERSION=1: CMake's Android support without an NDK
		# (llvm_android does the same)
		-DCMAKE_SYSTEM_NAME=Android -DCMAKE_SYSTEM_VERSION=1 -DANDROID=1
		-DCMAKE_SYSTEM_PROCESSOR=armv7-a
		-DCMAKE_C_COMPILER="$cc" -DCMAKE_CXX_COMPILER="$S2I/bin/clang++"
		-DCMAKE_ASM_COMPILER="$cc"
		-DCMAKE_C_COMPILER_TARGET="$triple" -DCMAKE_CXX_COMPILER_TARGET="$triple"
		-DCMAKE_ASM_COMPILER_TARGET="$triple"
		-DCMAKE_AR="$S2I/bin/llvm-ar" -DCMAKE_RANLIB="$S2I/bin/llvm-ranlib"
		-DCMAKE_NM="$S2I/bin/llvm-nm" -DCMAKE_STRIP="$S2I/bin/llvm-strip"
		-DCMAKE_SYSROOT="$SYSROOT"
		-DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags" -DCMAKE_ASM_FLAGS="$flags"
		-DCMAKE_EXE_LINKER_FLAGS="-fuse-ld=lld" -DCMAKE_SHARED_LINKER_FLAGS="-fuse-ld=lld"
		-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY
		-DLLVM_CMAKE_DIR="$S2I/lib/cmake/llvm"
	)
	rm -rf "$ART"; mkdir -p "$ART"
	# 1. builtins (libclang_rt.builtins-arm-android.a)
	"$CMAKE" -S "$LLVM/compiler-rt/lib/builtins" -B "$ART/builtins" "${common[@]}" \
		-DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON -DCOMPILER_RT_BUILD_BUILTINS=ON \
		-DCMAKE_INSTALL_PREFIX="$res" -DCOMPILER_RT_INSTALL_PATH="$res" \
		-DLLVM_ENABLE_PER_TARGET_RUNTIME_DIR=OFF
	"$NINJA" -C "$ART/builtins" -j"$JOBS" install
	# 2. libunwind.a, which the driver links for Android targets
	#    (lib/linux/arm/libunwind.a in the resource dir, as AOSP ships it),
	#    and a static libc++abi, which the sanitizer runtimes link
	#    (SANITIZER_CXX_ABI=libcxxabi) and the NDK sysroot llvm_android builds
	#    against carries; it goes into our sysroot
	"$CMAKE" -S "$LLVM/runtimes" -B "$ART/unwind" "${common[@]}" \
		-DLLVM_ENABLE_RUNTIMES="libunwind;libcxxabi;libcxx" \
		-DLIBUNWIND_ENABLE_SHARED=OFF -DLIBUNWIND_USE_COMPILER_RT=ON \
		-DLIBUNWIND_HAS_PTHREAD_LIB=OFF \
		-DLIBCXXABI_ENABLE_SHARED=OFF -DLIBCXXABI_USE_COMPILER_RT=ON \
		-DLIBCXXABI_USE_LLVM_UNWINDER=ON -DLIBCXXABI_HAS_PTHREAD_LIB=OFF \
		-DLIBCXX_ENABLE_SHARED=OFF -DLIBCXX_HAS_PTHREAD_LIB=OFF -DLIBCXX_HAS_RT_LIB=OFF \
		-DLIBCXX_USE_COMPILER_RT=ON -DLIBCXX_INCLUDE_BENCHMARKS=OFF \
		-DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=ON \
		-DCMAKE_INSTALL_PREFIX="$ART/unwind-install"
	"$NINJA" -C "$ART/unwind" -j"$JOBS" install-unwind install-cxxabi install-cxx-headers
	mkdir -p "$res/lib/linux/arm"
	cp "$ART/unwind-install/lib/libunwind.a" "$res/lib/linux/arm/libunwind.a"
	# libc++abi and the libc++ headers (libFuzzer, a static archive,
	# compiles against them) into the sysroot, as the NDK's has them
	cp "$ART/unwind-install/lib/libc++abi.a" "$SYSROOT/usr/lib/"
	mkdir -p "$SYSROOT/usr/include/c++"
	cp -a "$ART/unwind-install/include/c++/v1" "$SYSROOT/usr/include/c++/"
	# 3. the sanitizer & profile runtimes, like llvm_android's
	#    CompilerRTBuilder (platform config)
	#    No private libc++ for libFuzzer (COMPILER_RT_USE_LIBCXX=OFF): its
	#    ExternalProject sub-build fails in CMake's Android detection
	#    without an NDK.
	"$CMAKE" -S "$LLVM/compiler-rt" -B "$ART/compiler-rt" "${common[@]}" \
		-DCOMPILER_RT_DEFAULT_TARGET_ONLY=ON \
		-DCOMPILER_RT_BUILD_BUILTINS=OFF -DCOMPILER_RT_USE_BUILTINS_LIBRARY=ON \
		-DCOMPILER_RT_USE_LIBCXX=OFF \
		-DCOMPILER_RT_BUILD_LIBFUZZER=ON -DCOMPILER_RT_BUILD_ORC=OFF \
		-DCOMPILER_RT_BUILD_MEMPROF=OFF -DCOMPILER_RT_BUILD_XRAY=OFF \
		-DCOMPILER_RT_INCLUDE_TESTS=OFF \
		-DSANITIZER_CXX_ABI=libcxxabi \
		-DSANITIZER_COMMON_LINK_LIBS="-lunwind" \
		-DSANITIZER_COMMON_LINK_FLAGS="-Wl,-z,defs" \
		-DCOMPILER_RT_HWASAN_WITH_INTERCEPTORS=OFF \
		-DLIBCXX_HAS_PTHREAD_LIB=OFF -DLIBCXX_HAS_RT_LIB=OFF -DLIBCXXABI_HAS_PTHREAD_LIB=OFF \
		-DCOMPILER_RT_HAS_LIBRT=OFF -DCOMPILER_RT_HAS_LIBPTHREAD=OFF \
		-DANDROID_NATIVE_API_LEVEL=21 \
		-DCMAKE_INSTALL_PREFIX="$res" -DCOMPILER_RT_INSTALL_PATH="$res" \
		-DLLVM_ENABLE_PER_TARGET_RUNTIME_DIR=OFF
	"$NINJA" -C "$ART/compiler-rt" -j"$JOBS" install
	# soong's libFuzzer module wants lib/linux/arm/libFuzzer.a (llvm_android
	# copies it the same way) and its headers in prebuilt_include
	cp "$res/lib/linux/libclang_rt.fuzzer-arm-android.a" "$res/lib/linux/arm/libFuzzer.a"
	touch "$ART/.done"
}

step_install() {
	rm -rf "$DST"; mkdir -p "$DST"
	cp -a "$S2I/." "$DST/"
	# The LLVM/clang/lld development files aren't part of AOSP's prebuilt
	rm -rf "$DST/include/llvm" "$DST/include/llvm-c" "$DST/include/clang" \
		"$DST/include/clang-c" "$DST/include/lld" "$DST/lib/cmake"
	rm -f "$DST"/lib/libLLVM[A-Z]*.a "$DST"/lib/libclang[A-Z]*.a "$DST"/lib/liblld*.a \
		"$DST"/lib/libfindAllSymbols.a
	# 8.1 soong/make look for the runtimes in lib64/clang/<ver>/lib/linux
	ln -sfn lib "$DST/lib64"
	mkdir -p "$DST/prebuilt_include/llvm/lib/Fuzzer"
	cp "$LLVM"/compiler-rt/lib/fuzzer/*.h "$LLVM"/compiler-rt/lib/fuzzer/*.def \
		"$DST/prebuilt_include/llvm/lib/Fuzzer/"
	printf '%s.0.%s\nbased on r%s\nfor additional information on LLVM revision and cherry-picks, see clang_source_info.md\n' \
		"$VER" "$PATCH_LEVEL" "$SVN" > "$DST/AndroidVersion.txt"
	{
		echo "Base revision: [$LLVM_SHA](https://github.com/llvm/llvm-project/commits/$LLVM_SHA)"
		echo
		echo "Patches from toolchain/llvm_android $LLVM_ANDROID_SHA (patches/PATCHES.json, version_range covering $SVN):"
		echo
		sed "s|^|- https://android.googlesource.com/toolchain/llvm_android/+/$LLVM_ANDROID_SHA/patches/|" "$SRC/patches.applied"
		echo
		echo "Built for linux-arm64 by build-env/build-aosp-clang.sh (no PGO/BOLT/LTO)."
	} > "$DST/clang_source_info.md"
	cp "$LLVM/llvm/LICENSE.TXT" "$DST/NOTICE"
	# soong's libclang_rt.* and libFuzzer modules live in linux-x86 and look
	# for <version>/lib64/clang/<ver>/lib/linux next to themselves
	ln -sfn ../linux-arm64/$NAME "$TOP/prebuilts/clang/host/linux-x86/$NAME"
	"$DST/bin/clang" --version
	du -sh "$DST"
}

steps=("$@")
[ ${#steps[@]} -eq 0 ] && steps=(fetch patch stage1 stage2 android install)
for s in "${steps[@]}"; do
	echo "== $s ($(date +%T))"
	"step_$s"
done
echo "== done ($(date +%T))"
