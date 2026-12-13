# --- [SOURCE] ---------------------------------------------------------------------------

vcpkg_from_github(
    OUT_SOURCE_PATH SOURCE_PATH
    REPO google/benchmark
    REF 029abf3a1cd88e4c501ae34e14a89ac19757a444 # Preserves diagnostics when all runs in a complexity family fail
    SHA512 f756a2788399a63d0ee9bf3a42eb8f2c40a2765cb253c5095a2bd7498ca9e1e11961d8af499e0e5d0be9fa187e1189f197dda84888e8bfebc15cb94325827907
    HEAD_REF main
    PATCHES memory-iterations.patch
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
