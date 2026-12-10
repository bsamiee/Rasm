if(NOT TARGET rasm-metal OR NOT APPLE OR NOT CMAKE_CXX_COMPILER_ID STREQUAL "AppleClang" OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

if((CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64") OR (NOT CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64"))
    return()
endif()

project(rasm-metal-denoiser-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_library(foundation_framework Foundation NO_CACHE REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
find_package(OpenImageDenoise CONFIG REQUIRED)
find_library(metal_framework Metal NO_CACHE REQUIRED)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-metal-denoiser-tests denoiser_test.mm)
target_link_libraries(
    rasm-metal-denoiser-tests
    PRIVATE rasm-metal rasm-test-catch2-main magic_enum::magic_enum OpenImageDenoise::OpenImageDenoise "${metal_framework}" "${foundation_framework}"
)
catch_discover_tests(rasm-metal-denoiser-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-metal-denoiser-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 180 RESOURCE_LOCK rasm_gpu)
