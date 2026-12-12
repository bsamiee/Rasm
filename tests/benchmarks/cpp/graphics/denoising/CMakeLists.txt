if(NOT TARGET rasm-bench OR NOT TARGET rasm-denoising OR NOT TARGET rasm-test-metal-buffer)
    return()
endif()

project(rasm-denoising-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_library(metal_framework Metal NO_CACHE REQUIRED)
find_library(foundation_framework Foundation NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-denoising-bench main.mm)
target_link_libraries(
    rasm-denoising-bench
    PRIVATE rasm-denoising rasm-bench rasm-test-metal-buffer OpenImageDenoise::OpenImageDenoise "${metal_framework}" "${foundation_framework}"
)
