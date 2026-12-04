# --- [SOURCE] ---------------------------------------------------------------------------

vcpkg_download_distfile(
    archive
    URLS "https://github.com/RenderKit/oidn/releases/download/v${VERSION}/oidn-${VERSION}.src.tar.gz"
    FILENAME "oidn-${VERSION}.src.tar.gz"
    SHA512 fee6ff6d8b0b496965ef805e9aa009a087122e26151ef34e0147d7c60fbb8edffb2492d7d0a02ad66e2dec6fd5bbd788598f453936f155e66a4016d7ed858ee3
)
vcpkg_extract_source_archive(SOURCE_PATH ARCHIVE "${archive}" PATCHES metal-streamed-unet.patch rt-without-ldr-weights.patch)
vcpkg_replace_string("${SOURCE_PATH}/cmake/oidn_platform.cmake" "set(CMAKE_OSX_DEPLOYMENT_TARGET 11.0)" "")
vcpkg_replace_string("${SOURCE_PATH}/cmake/oidn_platform.cmake" [[append(OIDN_C_CXX_FLAGS_RELEASE "-fstack-protector")]] "")
vcpkg_replace_string("${SOURCE_PATH}/cmake/oidn_platform.cmake" [[append\(CMAKE_(SHARED|EXE)_LINKER_FLAGS "-Wl,-bind_at_load"\)]] "" REGEX)
vcpkg_replace_string("${SOURCE_PATH}/CMakeLists.txt" "install(EXPORT OpenImageDenoise_Exports" "install(EXPORT OpenImageDenoise_Exports NAMESPACE OpenImageDenoise::")

# --- [BUILD] ----------------------------------------------------------------------------

vcpkg_check_linkage(ONLY_DYNAMIC_LIBRARY)
vcpkg_find_acquire_program(PYTHON3)
vcpkg_cmake_configure(
    SOURCE_PATH "${SOURCE_PATH}"
    OPTIONS -DOIDN_APPS=OFF -DOIDN_DEVICE_CPU=OFF -DOIDN_DEVICE_METAL=ON -DOIDN_LIBRARY_NAME=rasm-oidn -DOIDN_LIBRARY_VERSIONED=OFF "-DPython_EXECUTABLE=${PYTHON3}"
)

# --- [INSTALL] --------------------------------------------------------------------------

vcpkg_cmake_install()
vcpkg_cmake_config_fixup(PACKAGE_NAME OpenImageDenoise CONFIG_PATH "lib/cmake/OpenImageDenoise-${VERSION}")
file(REMOVE_RECURSE "${CURRENT_PACKAGES_DIR}/share/doc")
vcpkg_install_copyright(FILE_LIST "${SOURCE_PATH}/LICENSE.txt" "${SOURCE_PATH}/third-party-programs.txt")
