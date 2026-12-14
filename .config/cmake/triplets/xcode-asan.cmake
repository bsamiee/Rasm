# --- [VCPKG_TRIPLET] --------------------------------------------------------------------

# --- [TARGET_PLATFORM]

include("${CMAKE_CURRENT_LIST_DIR}/xcode.cmake")

# --- [SANITIZERS]

list(APPEND VCPKG_HASH_ADDITIONAL_FILES "${CMAKE_CURRENT_LIST_DIR}/xcode.cmake")
list(APPEND VCPKG_CMAKE_CONFIGURE_OPTIONS -DTOOLCHAIN_SANITIZERS=address)
