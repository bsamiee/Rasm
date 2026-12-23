# --- [VCPKG_TRIPLET] --------------------------------------------------------------------

# --- [TARGET_PLATFORM]

include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")
set(VCPKG_OSX_ARCHITECTURES "${processor}")

# --- [TOOLCHAIN]

list(APPEND VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/llvm.cmake" "${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}" "$ENV{SDKROOT}/usr/include/c++/v1/__config_site")
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchains/xcode.cmake")
