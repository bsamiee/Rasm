# --- [SOURCE] ---------------------------------------------------------------------------

vcpkg_from_github(
    OUT_SOURCE_PATH SOURCE_PATH
    REPO google/benchmark
    REF 7440d55e581abea0a69bc29967df8b0dd9a66b97
    SHA512 add0fa66bbe1dacd8a6d796e2e9a4942d8a7747ca748564d25125972e8c77c5965671fd990343806e4bc85aeb35f2b8c8a64dc31a7d74186916fd725b98fa5da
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
