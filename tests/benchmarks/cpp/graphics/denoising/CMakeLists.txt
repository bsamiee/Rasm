if(NOT TARGET rasm-bench OR NOT TARGET rasm-denoising)
    return()
endif()

project(rasm-denoising-bench LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(OpenImageDenoise CONFIG REQUIRED)
find_library(metal_framework Metal NO_CACHE REQUIRED)
find_library(foundation_framework Foundation NO_CACHE REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-denoising-bench main.mm)
target_link_libraries(rasm-denoising-bench PRIVATE rasm-denoising rasm-bench OpenImageDenoise::OpenImageDenoise "${metal_framework}" "${foundation_framework}")
