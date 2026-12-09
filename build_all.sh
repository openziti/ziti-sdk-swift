#!/bin/sh

#
# Requires on path:
#   - xcodebuild
#   - cmake
#   - xcpretty
#
# The tunnel SDK is built by build_tsdk.sh (also used by CI).
#
# `CONFIGURATION=Debug /bin/sh $0` to build Debug configuration
#

PROJECT_ROOT=$(cd `dirname $0` && pwd)
DERIVED_DATA_PATH="${PROJECT_ROOT}/DerivedData/CZiti"
C_SDK_ROOT="${PROJECT_ROOT}/deps/ziti-tunnel-sdk-c"
: ${CONFIGURATION:="Release"}
# make for iOS, macOS, or All
: ${FOR:="All"}
# make for simulators
: ${SIMS:="Yes"}

function build_tsdk {
   "${PROJECT_ROOT}/build_tsdk.sh" "$1" "$2"
   if [ $? -ne 0 ] ; then
      exit 1
   fi
}

if ! command -v xcpretty > /dev/null; then
  xcpretty() { echo "install xcpretty for more legible xcodebuild output"; cat; }
fi

function build_cziti {
   scheme=$1
   sdk=$2
   arch_flags=$3

   if [ -n "${ASAN_ENABLED}" -a "${FOR}" = "macOS" ]; then
       asan_flags="-enableAddressSanitizer YES"
   fi

   echo "Building ${scheme} ${sdk}"
   set -o pipefail && xcodebuild build \
      -derivedDataPath ./DerivedData/CZiti \
      -configuration ${CONFIGURATION} \
      -scheme ${scheme} \
      ${arch_flags} \
      ${asan_flags} \
      -sdk ${sdk} \
      | xcpretty

   if [ $? -ne 0 ] ; then
      echo "Unable to xcodebuild ${scheme} ${sdk}"
      exit 1
   fi
}

rm -rf ${DERIVED_DATA_PATH}
if [ $? -ne 0 ] ; then
   echo "Unable to remove ${DERIVED_DATA_PATH}"
   exit 1
fi

if [ "${FOR}" = "All" ] || [ "${FOR}" = "iOS" ] ; then
   build_tsdk 'build-iphoneos-arm64' 'iOS-arm64'
fi

if [ "${SIMS}" = "Yes" ] && { [ "${FOR}" = "All" ] || [ "${FOR}" = "iOS" ]; } ; then
   build_tsdk 'build-iphonesimulator-x86_64' 'iOS-Simulator-x86_64'
   build_tsdk 'build-iphonesimulator-arm64' 'iOS-Simulator-arm64'
fi

if [ "${FOR}" = "All" ] || [ "${FOR}" = "macOS" ] ; then
  if [ "${ONLY_ACTIVE_ARCH}" = "YES" ]; then
     active_arch=$(uname -m)
     build_tsdk "build-macosx-${active_arch}" "macOS-${active_arch}"
  else
    build_tsdk 'build-macosx-arm64' 'macOS-arm64'
    build_tsdk 'build-macosx-x86_64' 'macOS-x86_64'
  fi
fi

if [ "${FOR}" = "All" ] || [ "${FOR}" = "iOS" ] ; then
   build_cziti 'CZiti-iOS' 'iphoneos' '-arch arm64'
fi

if [ "${SIMS}" = "Yes" ] && { [ "${FOR}" = "All" ] || [ "${FOR}" = "iOS" ]; } ; then
   build_cziti 'CZiti-iOS' 'iphonesimulator' '-arch x86_64 -arch arm64 ONLY_ACTIVE_ARCH=NO'
fi

if [ "${FOR}" = "All" ] || [ "${FOR}" = "macOS" ] ; then
   if [ "${ONLY_ACTIVE_ARCH}" = "YES" ]; then
     active_arch=$(uname -m)
     build_cziti 'CZiti-macOS' 'macosx' "-arch ${active_arch} ONLY_ACTIVE_ARCH=YES"
  else
     build_cziti 'CZiti-macOS' 'macosx' '-arch x86_64 -arch arm64 ONLY_ACTIVE_ARCH=NO'
  fi
fi

/bin/sh ${PROJECT_ROOT}/make_dist.sh
if [ $? -ne 0 ] ; then
   echo "Unable to create distribution"
   exit 1
fi
