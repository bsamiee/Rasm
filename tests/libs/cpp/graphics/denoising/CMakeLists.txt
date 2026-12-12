if(NOT TARGET rasm-denoising)
    return()
endif()

add_subdirectory(package)

if(NOT TARGET rasm-test-metal)
    return()
endif()

project(rasm-denoising-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_library(foundation_framework Foundation NO_CACHE REQUIRED)
find_library(metal_framework Metal NO_CACHE REQUIRED)
find_library(metalfx_framework MetalFX NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-denoising-tests denoiser_test.mm metalfx_test.mm)
target_link_libraries(
    rasm-denoising-tests
    PRIVATE rasm-denoising rasm-test-catch2-main magic_enum::magic_enum OpenImageDenoise::OpenImageDenoise "${metal_framework}" "${metalfx_framework}" "${foundation_framework}"
)
rasm_test(rasm-denoising-tests TIMEOUT 180 LOCK rasm_gpu)
