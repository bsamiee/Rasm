# --- [VCPKG_TRIPLET] --------------------------------------------------------------------

# --- [TARGET_PLATFORM]

include("${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")

# --- [TOOLCHAIN]

list(APPEND VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/llvm.cmake")
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchains/xcode.cmake")

# --- [PORTS]

if(PORT STREQUAL "oidn")
    set(VCPKG_LIBRARY_LINKAGE dynamic)
endif()
