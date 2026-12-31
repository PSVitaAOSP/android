#!/bin/bash
# Run a command (or an interactive shell) in the native arm64 LineageOS 15.1
# build container.
#
#   android/build-env/run.sh --build-image   # (re)build the image
#   android/build-env/run.sh                  # interactive shell
#   android/build-env/run.sh 'source build/envsetup.sh && \
#       lunch lineage_vita-userdebug && m -j$(nproc)'
#
# First-time setup of the native host tools (once per tree, idempotent):
#   android/build-env/run.sh android/build-env/setup-host-tools.sh
#
# The tree is mounted at the same absolute path inside the container as on
# the host, so out/ and the generated ninja files stay valid on both sides.
# The container runs as the calling uid/gid. HOME and the ccache directory
# live in $AOSP_ENV_DIR (default ~/.cache/lineage-15.1-vita-builder).
set -e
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
ARCH="$(uname -m)"
case "$ARCH" in
	x86_64|amd64)  ARCH_TAG=amd64 ;;
	aarch64|arm64) ARCH_TAG=arm64 ;;
	*) echo "Unsupported host architecture: $ARCH" >&2; exit 1 ;;
esac
IMAGE="${AOSP_IMAGE:-lineage-15.1-vita-builder:$ARCH_TAG}"
DOCKERFILE="$HERE/Dockerfile.$ARCH_TAG"
ENV_DIR="${AOSP_ENV_DIR:-$HOME/.cache/lineage-15.1-vita-builder}"

if [ "$1" = "--build-image" ]; then
	exec docker build -t "$IMAGE" -f "$DOCKERFILE" "$HERE"
fi

mkdir -p "$ENV_DIR/home" "$ENV_DIR/ccache"
# passwd/group entries for the calling user, so whoami & co. (e.g. the
# kernel's version string) resolve the uid inside the container
docker run --rm "$IMAGE" cat /etc/passwd > "$ENV_DIR/passwd"
docker run --rm "$IMAGE" cat /etc/group > "$ENV_DIR/group"
grep -q "^[^:]*:[^:]*:$(id -u):" "$ENV_DIR/passwd" ||
	echo "$(id -un):x:$(id -u):$(id -g)::$ENV_DIR/home:/bin/bash" >> "$ENV_DIR/passwd"
grep -q "^[^:]*:[^:]*:$(id -g):" "$ENV_DIR/group" ||
	echo "$(id -gn):x:$(id -g):" >> "$ENV_DIR/group"
tty=-i
[ -t 0 ] && [ -t 1 ] && tty=-it

cmd=(bash)
[ $# -gt 0 ] && cmd=(bash -c "$*")

exec docker run --rm --init $tty \
	--user "$(id -u):$(id -g)" \
	-e HOME="$ENV_DIR/home" -e USER="$(id -un)" \
	-e USE_CCACHE="${USE_CCACHE:-1}" -e CCACHE_DIR="$ENV_DIR/ccache" \
	-e CCACHE_EXEC=/usr/bin/ccache \
	-v "$TREE:$TREE" -v "$ENV_DIR:$ENV_DIR" \
	-v "$ENV_DIR/passwd:/etc/passwd:ro" -v "$ENV_DIR/group:/etc/group:ro" \
	-w "$TREE" \
	"$IMAGE" "${cmd[@]}"
