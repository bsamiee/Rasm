# --- [VCPKG_TRIPLET] --------------------------------------------------------------------

# --- [TARGET_PLATFORM]

include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")

# --- [TOOLCHAIN]

list(APPEND VCPKG_ENV_PASSTHROUGH_UNTRACKED RHINO_SDK_CPP_ROOT)
list(APPEND VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/llvm.cmake" "${CMAKE_CURRENT_LIST_DIR}/../../xcode.xcconfig")
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchains/xcode.cmake")
