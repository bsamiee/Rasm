if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-metal)
    return()
endif()

project(rasm-metal-denoise-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)
find_package(OpenImageDenoise CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-metal-denoise-bench main.mm)
target_link_libraries(
    rasm-metal-denoise-bench
    PRIVATE rasm-metal rasm-bench-support OpenImageDenoise::OpenImageDenoise
)
target_link_options(rasm-metal-denoise-bench PRIVATE "SHELL:-framework Metal")
set_target_properties(
    rasm-metal-denoise-bench
    PROPERTIES
        LINKER_LANGUAGE OBJCXX
        BUILD_RPATH
            "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}/lib;$<TARGET_FILE_DIR:rasm-metal>;$<TARGET_FILE_DIR:rasm-bench-interposer>"
)
