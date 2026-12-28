# --- [VCPKG_TRIPLET] --------------------------------------------------------------------

# --- [TARGET_PLATFORM]

cmake_host_system_information(RESULT processor QUERY OS_PLATFORM)
if(processor MATCHES "^(aarch64|arm64|ARM64)$")
    set(VCPKG_TARGET_ARCHITECTURE arm64)
else()
    set(VCPKG_TARGET_ARCHITECTURE x64)
endif()
if(NOT CMAKE_HOST_WIN32)
    set(VCPKG_CMAKE_SYSTEM_NAME "${CMAKE_HOST_SYSTEM_NAME}")
    set(VCPKG_CMAKE_CONFIGURE_OPTIONS -DCMAKE_CROSSCOMPILING=OFF "-DCMAKE_SYSTEM_PROCESSOR=${processor}")
endif()

# --- [LINKAGE_AND_BUILD_TYPE]

set(VCPKG_LIBRARY_LINKAGE static)
if(CMAKE_HOST_WIN32)
    set(VCPKG_CRT_LINKAGE static)
    set(VCPKG_CMAKE_CONFIGURE_OPTIONS -DCMAKE_POLICY_DEFAULT_CMP0091=NEW)
else()
    set(VCPKG_CRT_LINKAGE dynamic)
    set(VCPKG_BUILD_TYPE release)
endif()

# --- [TOOLCHAIN]

set(VCPKG_ENV_PASSTHROUGH MACOSX_DEPLOYMENT_TARGET SDKROOT VCPKG_ABI_ENVIRONMENT_ID)
execute_process(COMMAND "${CMAKE_COMMAND}" -E environment OUTPUT_VARIABLE launched)
string(REPLACE "\n" ";" launched "${launched}")
list(FILTER launched INCLUDE REGEX "^(SCCACHE_[A-Z_]+|CMAKE_[A-Z]+_COMPILER_LAUNCHER)=")
list(TRANSFORM launched REPLACE "=.*" "")
set(VCPKG_ENV_PASSTHROUGH_UNTRACKED PATH ${launched})
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchains/llvm.cmake")
set(VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_FILE}" "${CMAKE_CURRENT_LIST_DIR}/../toolchains/clang.cmake" "${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}")
if(CMAKE_HOST_APPLE)
    list(APPEND VCPKG_HASH_ADDITIONAL_FILES "$ENV{SDKROOT}/System/Library/CoreServices/SystemVersion.plist")
endif()
