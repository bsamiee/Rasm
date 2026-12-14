# --- [VCPKG_TRIPLET] --------------------------------------------------------------------

# --- [TARGET_PLATFORM]

include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")
set(VCPKG_OSX_ARCHITECTURES "${processor}")

# --- [TOOLCHAIN]

list(
    APPEND
    VCPKG_HASH_ADDITIONAL_FILES
    "${CMAKE_CURRENT_LIST_DIR}/llvm.cmake"
    "${CMAKE_CURRENT_LIST_DIR}/../toolchains/llvm.cmake"
    "${CMAKE_CURRENT_LIST_DIR}/../toolchains/macos/__config_site"
    "${CMAKE_CURRENT_LIST_DIR}/../toolchains/macos/project.cmake"
)
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchains/xcode.cmake")
