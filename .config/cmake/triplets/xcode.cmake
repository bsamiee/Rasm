# --- [VCPKG_TRIPLET] --------------------------------------------------------------------

# --- [TARGET_PLATFORM]

include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")

# --- [TOOLCHAIN]

list(APPEND VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchains/xcode.cmake")

# --- [PORTS]

if(PORT STREQUAL "oidn")
    unset(VCPKG_ENV_PASSTHROUGH)
    set(VCPKG_LIBRARY_LINKAGE dynamic)
    list(APPEND VCPKG_CMAKE_CONFIGURE_OPTIONS -DOIDN_DEVICE_CPU=OFF -DOIDN_DEVICE_METAL=ON -DOIDN_LIBRARY_NAME=rasm-oidn -DOIDN_LIBRARY_VERSIONED=OFF)
endif()
