# --- [SOURCE] ---------------------------------------------------------------------------

vcpkg_from_github(
    OUT_SOURCE_PATH SOURCE_PATH
    REPO asg017/sqlite-vec
    REF "v${VERSION}"
    SHA512 3e809fa11e290d7120b7aed5d3a650745b0412ef28f8eb519ff049d3fb341cec07fc1a22c32a8a703604b29cc6567bf19588f9ba52ec1055a0b156be2b740629
    PATCHES popcount.patch
)

# --- [BUILD] ----------------------------------------------------------------------------

vcpkg_check_linkage(ONLY_DYNAMIC_LIBRARY)
set(VCPKG_BUILD_TYPE release)
file(COPY "${CMAKE_CURRENT_LIST_DIR}/CMakeLists.txt" DESTINATION "${SOURCE_PATH}")
vcpkg_cmake_configure(SOURCE_PATH "${SOURCE_PATH}")

# --- [INSTALL] --------------------------------------------------------------------------

vcpkg_cmake_install()
set(VCPKG_POLICY_EMPTY_INCLUDE_FOLDER enabled)
set(VCPKG_POLICY_DLLS_WITHOUT_LIBS enabled)
vcpkg_install_copyright(FILE_LIST "${SOURCE_PATH}/LICENSE-MIT" "${SOURCE_PATH}/LICENSE-APACHE")
