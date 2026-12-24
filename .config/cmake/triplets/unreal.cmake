# --- [VCPKG_TRIPLET] --------------------------------------------------------------------

# --- [TARGET_PLATFORM]

include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")

# --- [TOOLCHAIN]

list(APPEND VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/llvm.cmake" "$ENV{UNREAL_ENGINE_ROOT}/Engine/Build/Build.version")
string(STRIP "$ENV{LINUX_MULTIARCH_ROOT}" unreal_linux_root)
if(CMAKE_HOST_APPLE)
    list(APPEND VCPKG_HASH_ADDITIONAL_FILES "$ENV{UNREAL_ENGINE_ROOT}/Engine/Config/Mac/Mac_SDK.json")
elseif(NOT unreal_linux_root STREQUAL "")
    list(APPEND VCPKG_ENV_PASSTHROUGH LINUX_MULTIARCH_ROOT)
else()
    list(APPEND VCPKG_HASH_ADDITIONAL_FILES "$ENV{UNREAL_ENGINE_ROOT}/Engine/Config/Linux/Linux_SDK.json")
endif()
unset(unreal_linux_root)
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchains/unreal.cmake")
