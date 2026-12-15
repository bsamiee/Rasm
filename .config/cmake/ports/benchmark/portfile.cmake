# --- [SOURCE] ---------------------------------------------------------------------------

vcpkg_from_github(
    OUT_SOURCE_PATH SOURCE_PATH
    REPO google/benchmark
    REF 7a233d1c4d1525c91e81ec05b0928694b146585a
    SHA512 821b39aa9b09a221069aab345315629b12110f11e647ea988f443ad80803871d1c20d14f08e5979a51f805a9573347873186a94788828182e456e1d8f1127e20
    HEAD_REF main
)

# --- [BUILD] ----------------------------------------------------------------------------

vcpkg_check_features(OUT_FEATURE_OPTIONS options FEATURES tools BENCHMARK_INSTALL_TOOLS)
vcpkg_cmake_configure(SOURCE_PATH "${SOURCE_PATH}" OPTIONS -DBENCHMARK_ENABLE_TESTING=OFF -DBENCHMARK_INSTALL_DOCS=OFF -DBENCHMARK_ENABLE_WERROR=OFF ${options})

# --- [INSTALL] --------------------------------------------------------------------------

vcpkg_cmake_install()
vcpkg_copy_pdbs()
vcpkg_cmake_config_fixup(CONFIG_PATH lib/cmake/benchmark)
vcpkg_fixup_pkgconfig()
if("tools" IN_LIST FEATURES)
    file(MAKE_DIRECTORY "${CURRENT_PACKAGES_DIR}/tools")
    file(RENAME "${CURRENT_PACKAGES_DIR}/share/googlebenchmark/tools" "${CURRENT_PACKAGES_DIR}/tools/${PORT}")
    file(REMOVE_RECURSE "${CURRENT_PACKAGES_DIR}/share/googlebenchmark")
endif()
file(REMOVE_RECURSE "${CURRENT_PACKAGES_DIR}/debug/include" "${CURRENT_PACKAGES_DIR}/debug/share")
vcpkg_install_copyright(FILE_LIST "${SOURCE_PATH}/LICENSE")
