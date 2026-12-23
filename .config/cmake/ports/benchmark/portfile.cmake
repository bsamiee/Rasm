# --- [SOURCE] ---------------------------------------------------------------------------

vcpkg_from_github(
    OUT_SOURCE_PATH SOURCE_PATH
    REPO google/benchmark
    REF 44fe2bc08fd94dc07c531b8aa8c839e49f1314fc
    SHA512 b77fdf9fe486ca68b7af682d09041186b5b9ab2e247922bc1b1f78da62ff2a68a7ece9960821a6c05805e29ca24aadcfc74037486958202dfac2b55f5f91dbaf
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
