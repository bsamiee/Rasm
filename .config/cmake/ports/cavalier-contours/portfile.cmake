# --- [SOURCE] ---------------------------------------------------------------------------

vcpkg_from_github(
    OUT_SOURCE_PATH SOURCE_PATH
    REPO jbuckmccready/CavalierContours
    REF 31a012947aa2e7e9474e2ec90502825afe8b99a4
    SHA512 b0911256edbc2187f5119d492eeda3ef68e5da1b8f349342c0aa807f1cf1d10d1b790458e4ecae50a1d995d39abf804c2394c8cc3f690db7adbf9e78e2d1cdba
    HEAD_REF master
)

# --- [INSTALL] --------------------------------------------------------------------------

vcpkg_replace_string("${SOURCE_PATH}/include/cavc/vector.hpp" "#include <array>" "#include <algorithm>\n#include <array>")
set(VCPKG_BUILD_TYPE release)
file(COPY "${SOURCE_PATH}/include/cavc" DESTINATION "${CURRENT_PACKAGES_DIR}/include")
file(COPY "${CMAKE_CURRENT_LIST_DIR}/cavalier-contours-config.cmake" DESTINATION "${CURRENT_PACKAGES_DIR}/share/${PORT}")
vcpkg_install_copyright(FILE_LIST "${SOURCE_PATH}/LICENSE")
