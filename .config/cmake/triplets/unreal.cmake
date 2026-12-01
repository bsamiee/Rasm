# --- [VCPKG_TRIPLET] --------------------------------------------------------------------

# --- [TARGET_PLATFORM]

include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")
if(CMAKE_HOST_APPLE)
    set(VCPKG_OSX_ARCHITECTURES "arm64;x86_64")
else()
    set(VCPKG_TARGET_ARCHITECTURE x64)
endif()

# --- [TOOLCHAIN]

list(APPEND VCPKG_ENV_PASSTHROUGH_UNTRACKED LINUX_MULTIARCH_ROOT UNREAL_ENGINE_ROOT)
list(APPEND VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/llvm.cmake" "$ENV{UNREAL_ENGINE_ROOT}/Engine/Build/Build.version")
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchains/unreal.cmake")
