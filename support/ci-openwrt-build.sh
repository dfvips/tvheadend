#!/bin/sh
#
# Build a self-contained static tvheadend binary for musl-based OpenWrt.
# Runs inside an Alpine Linux container; see
# .github/workflows/build-openwrt.yml for the caller.
#

set -eu

# Skip pcloud lookups for the static libraries; the Vue dist is supplied
# through VUE_FILE_CACHE. pcloud_cache stays enabled because vue_cache
# requires it at configure time.
export GITHUB_ACTIONS=true

TARGET="${1:?usage: $0 <arch>}"
ROOTDIR=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
JOBS="${JOBS:-$(nproc)}"
BUILDDIR="${ROOTDIR}/build.linux"
OUTDIR="${BUILDDIR}/openwrt"

if [ -z "${VUE_FILE_CACHE:-}" ] || [ ! -d "${VUE_FILE_CACHE}" ]; then
  echo "VUE_FILE_CACHE must point at the directory holding the Vue UI tarball" >&2
  exit 1
fi

apk add --no-cache \
  bash \
  binutils \
  bsd-compat-headers \
  bzip2 \
  cmake \
  coreutils \
  gcc \
  gettext \
  gettext-dev \
  git \
  gzip \
  libdvbcsa-dev \
  linux-headers \
  make \
  musl-dev \
  openssl-dev \
  openssl-libs-static \
  patch \
  pcre2-dev \
  pcre2-static \
  pkgconf \
  python3 \
  py3-requests \
  wget \
  xz \
  zlib-dev \
  zlib-static

git config --global --add safe.directory "${ROOTDIR}"

# Alpine ships no static liburiparser; build it from source.
URIPARSER_VER=0.9.8
URIPARSER_SHA256=1d71c054837ea32a31e462bce5a1af272379ecf511e33448e88100b87ff73b2e
URIPARSER_TAR=/tmp/uriparser.tar.xz
wget -q -O "${URIPARSER_TAR}" \
  "https://github.com/uriparser/uriparser/releases/download/uriparser-${URIPARSER_VER}/uriparser-${URIPARSER_VER}.tar.xz"
printf '%s  %s\n' "${URIPARSER_SHA256}" "${URIPARSER_TAR}" > /tmp/uriparser.sha256
sha256sum -c /tmp/uriparser.sha256
tar -C /tmp -xf "${URIPARSER_TAR}"
cmake -S "/tmp/uriparser-${URIPARSER_VER}" -B /tmp/uriparser-build \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX=/usr \
  -DCMAKE_INSTALL_LIBDIR=lib \
  -DBUILD_SHARED_LIBS=OFF \
  -DURIPARSER_BUILD_DOCS=OFF \
  -DURIPARSER_BUILD_TESTS=OFF \
  -DURIPARSER_BUILD_TOOLS=OFF
cmake --build /tmp/uriparser-build -j "${JOBS}"
cmake --install /tmp/uriparser-build

cd "${ROOTDIR}"

VUE_HASH=$(make -s -f Makefile.webui-vue source-hash \
  ROOTDIR="${ROOTDIR}" BUILDDIR="${BUILDDIR}")
if [ ! -f "${VUE_FILE_CACHE}/webui-vue-${VUE_HASH}.tgz" ]; then
  echo "Missing Vue UI artifact webui-vue-${VUE_HASH}.tgz" >&2
  exit 1
fi

# The escaped quotes must reach the compiler: the preprocessor needs a
# string literal, while the shell and make must not strip the quotes.
# shellcheck disable=SC2089,SC2090
CFLAGS="-DTVH_DEFAULT_LANGUAGE_UI=\"chi_CN\""
LDFLAGS="-static"
# shellcheck disable=SC2090
export CFLAGS LDFLAGS

./configure \
  --disable-pie \
  --enable-bundle \
  --enable-vue_cache \
  --disable-vue_build \
  --enable-ffmpeg_static \
  --disable-libx265 \
  --disable-libvpx \
  --disable-libtheora \
  --disable-libvorbis \
  --disable-libopus \
  --disable-libfdkaac \
  --disable-avahi \
  --disable-dbus_1 \
  --disable-libsystemd_daemon \
  --disable-vaapi \
  --disable-mmal \
  --disable-omx \
  --disable-nvenc \
  --disable-pngquant \
  --disable-ccache \
  --disable-execinfo \
  --python=python3
make -j "${JOBS}"

BIN="${OUTDIR}/tvheadend-openwrt-${TARGET}"
mkdir -p "${OUTDIR}"
install -m 0755 "${BUILDDIR}/tvheadend" "${BIN}"
strip --strip-all "${BIN}"

if readelf -d "${BIN}" 2>/dev/null | grep -q NEEDED; then
  echo "ERROR: ${BIN} is dynamically linked" >&2
  exit 1
fi

# Start the server once and check that the web UI defaults to Simplified Chinese.
SMOKE_DIR=$(mktemp -d)
"${BIN}" -c "${SMOKE_DIR}" -C --nostderr \
  --bindaddr 127.0.0.1 --http_port 19981 --htsp_port 19982 &
TVH_PID=$!
trap 'kill "${TVH_PID}" 2>/dev/null || true' EXIT

ok=0
i=0
while [ "${i}" -lt 20 ]; do
  if ! kill -0 "${TVH_PID}" 2>/dev/null; then
    echo "ERROR: tvheadend exited during startup" >&2
    exit 1
  fi
  if wget -S -O /dev/null "http://127.0.0.1:19981/redir/locale-vue.js" \
      2>&1 | grep -q 'tvh-vue\.zh-Hans\.js\.gz'; then
    ok=1
    break
  fi
  sleep 1
  i=$((i + 1))
done

if [ "${ok}" -ne 1 ]; then
  echo "ERROR: web UI did not default to Simplified Chinese" >&2
  exit 1
fi

kill "${TVH_PID}" 2>/dev/null || true
wait "${TVH_PID}" 2>/dev/null || true
trap - EXIT
rm -rf "${SMOKE_DIR}"

echo "Built ${BIN}"
