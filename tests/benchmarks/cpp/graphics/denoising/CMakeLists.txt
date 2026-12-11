if(NOT "benchmark" IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-denoising)
    return()
endif()

project(rasm-denoising-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(benchmark CONFIG REQUIRED)
find_package(OpenImageDenoise CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-denoising-bench main.mm)
target_link_libraries(rasm-denoising-bench PRIVATE rasm-denoising rasm-bench OpenImageDenoise::OpenImageDenoise)
target_link_options(rasm-denoising-bench PRIVATE "SHELL:-framework Metal")
set_target_properties(
    rasm-denoising-bench
    PROPERTIES LINKER_LANGUAGE OBJCXX BUILD_RPATH "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}/lib;$<TARGET_FILE_DIR:rasm-denoising>;$<TARGET_FILE_DIR:rasm-bench-interposer>"
)
