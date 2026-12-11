if(NOT TARGET rasm-denoising)
    return()
endif()

add_subdirectory(package)

if(NOT APPLE OR NOT CMAKE_CXX_COMPILER_ID STREQUAL "AppleClang" OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
if((CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64") OR (NOT CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64"))
    return()
endif()

project(rasm-denoising-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_library(foundation_framework Foundation NO_CACHE REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(OpenImageDenoise CONFIG REQUIRED)
find_library(metal_framework Metal NO_CACHE REQUIRED)
find_library(metalfx_framework MetalFX NO_CACHE REQUIRED)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-denoising-tests denoiser_test.mm metalfx_test.mm)
target_link_libraries(
    rasm-denoising-tests
    PRIVATE rasm-denoising rasm-test-catch2-main magic_enum::magic_enum OpenImageDenoise::OpenImageDenoise "${metal_framework}" "${metalfx_framework}" "${foundation_framework}"
)
set_target_properties(rasm-denoising-tests PROPERTIES BUILD_RPATH "$<TARGET_FILE_DIR:OpenImageDenoise::OpenImageDenoise>")
catch_discover_tests(rasm-denoising-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-denoising-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 180 RESOURCE_LOCK rasm_gpu)
