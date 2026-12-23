#!/bin/bash
#
# Builds the Linux library, runs its tests and packs release/regamedll-bin-<version>.zip.
# It runs in a container of Debian 11 with the packages of upstream's own CI: the library has to come out of the
# same toolchain as upstream's official builds.
#
#   docker run --rm -v "$PWD:/src" debian:11-slim bash /src/build-release.sh
#
# From Git Bash on Windows with MSYS_NO_PATHCONV=1 in front of it.
set -euo pipefail

SRC=$(cd "$(dirname "$0")" && pwd)
BUILD=/tmp/build

if [ ! -d "$SRC/regamedll/extra/cssdk/public" ]; then
	echo "regamedll/extra/cssdk is empty, get it with: git submodule update --init"
	exit 1
fi

echo "==== tools"
export DEBIAN_FRONTEND=noninteractive
# Debian 11 is only in the archive any more, and its security updates only in a snapshot. The snapshot is on https,
# so the certificates come first.
install_tools() {
	cat > /etc/apt/sources.list <<-END
		deb http://archive.debian.org/debian bullseye main
		deb http://archive.debian.org/debian bullseye-updates main
	END
	rm -f /etc/apt/sources.list.d/bullseye-security.list
	apt-get -o Acquire::Check-Valid-Until=false -o Acquire::Retries=5 update -qq &&
		apt-get -o Acquire::Retries=5 install -y -qq --no-install-recommends ca-certificates > /dev/null || return 1
	echo "deb https://snapshot-cloudflare.debian.org/archive/debian-security/20260831T000000Z bullseye-security main" \
		> /etc/apt/sources.list.d/bullseye-security.list
	apt-get -o Acquire::Check-Valid-Until=false -o Acquire::Retries=5 update -qq &&
		apt-get -o Acquire::Retries=5 install -y -qq gcc-multilib g++-multilib build-essential libc6-dev libc6-dev-i386 \
			git cmake rsync g++ gcc zip > /dev/null
}
for attempt in 1 2 3; do
	if install_tools; then
		break
	fi
	[ "$attempt" -lt 3 ] || exit 1
	sleep $((attempt * 20))
done
g++ --version | sed -n 1p

# the folder belongs to somebody else than the container's user, and Windows keeps no file modes
git config --global --add safe.directory "$SRC"
git config --global core.fileMode false
export CC=gcc CXX=g++

echo "==== tests"
# Upstream also plays recorded demos, but only against the Windows build
cmake -DCMAKE_BUILD_TYPE=Unittests -S "$SRC" -B "$BUILD/tests"
cmake --build "$BUILD/tests" -j"$(nproc)"
result=0
"$BUILD/tests/regamedll/cs" > "$BUILD/tests.log" 2> /dev/null || result=$?
cat "$BUILD/tests.log"
# 3 means that there were warnings but no failures
if [ "$result" -ne 0 ] && [ "$result" -ne 3 ]; then
	echo "the tests failed with exit code $result"
	exit 1
fi

echo "==== build"
cmake -S "$SRC" -B "$BUILD/library"
cmake --build "$BUILD/library" -j"$(nproc)"

echo "==== version"
# The build has written this file, the last number is the count of commits
header="$SRC/regamedll/version/appversion.h"
version=$(sed -n 's/^#define APP_VERSION_STRD "\([^"]*\)".*/\1/p' "$header" || true)
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
	echo "no version of four numbers in regamedll/version/appversion.h, found '$version'"
	exit 1
fi
grep "^#define APP_VERSION " "$header"

echo "==== check of the library"
library="$BUILD/library/regamedll/cs.so"
readelf -h "$library" | grep "Intel 80386"
nm -D --defined-only "$library" > "$BUILD/exports.txt"
for function in GiveFnptrsToDll GetEntityAPI GetNewDLLFunctions Server_GetBlendingInterface; do
	grep -E " T $function(@|$)" "$BUILD/exports.txt" || { echo "$function is not exported"; exit 1; }
done
ldd -r "$library" > "$BUILD/ldd.txt" 2>&1
if grep -i "undefined symbol\|not found" "$BUILD/ldd.txt"; then
	exit 1
fi
bash "$SRC/regamedll/version/glibc_test.sh" "$library"

echo "==== package"
# The same folders as in upstream's zip, without bin/win32. The file modes are set here because Windows keeps none.
package="$BUILD/package"
mkdir -p "$package/bin/linux32/cstrike/dlls" "$package/cssdk" "$SRC/release"
rsync -a --chmod=D755,F644 "$SRC/dist/" "$package/bin/linux32/cstrike/"
rsync -a --chmod=D755,F644 --exclude=.git --exclude=LICENSE --exclude=README.md "$SRC/regamedll/extra/cssdk/" "$package/cssdk/"
cp "$library" "$package/bin/linux32/cstrike/dlls/"
chmod 755 "$package/bin/linux32/cstrike/dlls/cs.so"
rm -f "$SRC/release/"*
(cd "$package" && zip -qr "$SRC/release/regamedll-bin-$version.zip" bin cssdk)
(cd "$SRC/release" && sha256sum *.zip > SHA256SUMS && cat SHA256SUMS)
echo "$version" > "$SRC/release/version"

echo "==== release notes"
# The commits stand in a code block, so that GitHub makes no mentions and links out of them
previous=$(git -C "$SRC" describe --tags --abbrev=0 --exclude "$version" 2> /dev/null || true)
{
	echo "Linux build of commit $(git -C "$SRC" rev-parse HEAD), without the Windows files."
	echo
	if [ -n "$previous" ]; then
		echo "Commits since $previous:"
		range=("refs/tags/$previous..HEAD")
	else
		echo "The last 20 commits:"
		range=(-n 20)
	fi
	echo
	echo '```'
	git -C "$SRC" log --format='%h %s' "${range[@]}"
	echo '```'
} > "$SRC/release/notes.md"
cat "$SRC/release/notes.md"
