include($ENV{VCPKG_ROOT}/triplets/community/x64-ios.cmake)
set(VCPKG_OSX_SYSROOT iphonesimulator)
# minimum iOS version, the same as CZiti's IPHONEOS_DEPLOYMENT_TARGET
set(VCPKG_OSX_DEPLOYMENT_TARGET 15.0)
