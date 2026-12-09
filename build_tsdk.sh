#!/usr/bin/env bash
#
# Build ziti-tunnel-sdk-c for one Apple platform. Used by build_all.sh and by CI.
#
# usage: build_tsdk.sh <build-dir-name> <toolchain>
#   e.g. build_tsdk.sh build-iphoneos-arm64 iOS-arm64
#
# Builds into deps/ziti-tunnel-sdk-c/<build-dir-name> (removed first) using
# deps/toolchains/<toolchain>.cmake. VCPKG_ROOT must be set.
#
# Environment:
#   CONFIGURATION   Debug for a Debug build; anything else builds RelWithDebInfo (default)
#   ASAN_ENABLED    if set, macOS builds use the address sanitizer
#   TSDK_LOG_DIR    if set, output is also written to <TSDK_LOG_DIR>/<build-dir-name>.log
#   CMAKE_BUILD_PARALLEL_LEVEL  number of parallel compile jobs (default: number of CPUs)
#
# On GitHub Actions (GITHUB_ACTIONS=true), vcpkg uses deps/ziti-tunnel-sdk-c/<toolchain>/vcpkg_cache
# as its only binary cache, read and write: CI.yml caches one directory per toolchain.
#

set -euo pipefail

if [ $# -ne 2 ]; then
   echo "usage: $0 <build-dir-name> <toolchain>" >&2
   exit 2
fi
name="$1"
toolchain="$2"

project_root="$(cd "$(dirname "$0")" && pwd)"
tsdk="${project_root}/deps/ziti-tunnel-sdk-c"
build_dir="${tsdk}/${name}"
toolchain_file="${project_root}/deps/toolchains/${toolchain}.cmake"

if [ ! -f "${toolchain_file}" ]; then
   echo "toolchain file not found: ${toolchain_file}" >&2
   exit 2
fi

cmake_build_type=RelWithDebInfo
if [ "${CONFIGURATION:-}" = "Debug" ]; then cmake_build_type=Debug; fi

# compile in parallel, one job per CPU, unless the caller chose a level
: "${CMAKE_BUILD_PARALLEL_LEVEL:=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
export CMAKE_BUILD_PARALLEL_LEVEL

if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
   vcpkg_cache="${tsdk}/${toolchain}/vcpkg_cache"
   mkdir -p "${vcpkg_cache}"
   export VCPKG_BINARY_SOURCES="clear;files,${vcpkg_cache},readwrite"
fi

asan_flags=()
if [ -n "${ASAN_ENABLED:-}" ] && [[ "${name}" == *macosx* ]]; then
   asan_flags=(-DCMAKE_C_FLAGS=-fsanitize=address -DCMAKE_CXX_FLAGS=-fsanitize=address)
fi

build() {
   echo "Building TSDK for ${name}; toolchain:${toolchain}; parallel jobs:${CMAKE_BUILD_PARALLEL_LEVEL}"
   rm -rf "${build_dir}"

   cmake -DCMAKE_BUILD_TYPE="${cmake_build_type}" \
      ${asan_flags[@]+"${asan_flags[@]}"} \
      -DTLSUV_TLSLIB=openssl \
      -DVCPKG_INSTALL_OPTIONS="--overlay-ports=${tsdk}/vcpkg-overlays/protobuf-c-runtime-only" \
      -DEXCLUDE_PROGRAMS=ON \
      -DZITI_TUNNEL_BUILD_TESTS=OFF \
      -DCMAKE_TOOLCHAIN_FILE="${toolchain_file}" \
      -DCMAKE_INSTALL_PREFIX="${build_dir}/cmake_installed" \
      -S "${tsdk}" -B "${build_dir}" \
   || { echo "Unable to cmake ${name}" >&2; return 1; }

   cmake --build "${build_dir}" \
   || { echo "Unable to cmake build ${name}" >&2; return 1; }

   # installing would let us clean up the lib/include paths in the xcode project
   # in theory, but at the moment the install targets in the cmake files are not
   # quite accurate.
   #cmake --install "${build_dir}"
}

if [ -n "${TSDK_LOG_DIR:-}" ]; then
   mkdir -p "${TSDK_LOG_DIR}"
   build 2>&1 | tee "${TSDK_LOG_DIR}/${name}.log"
else
   build
fi
