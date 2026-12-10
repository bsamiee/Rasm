if(NOT TARGET rasm-metal OR NOT APPLE OR NOT CMAKE_CXX_COMPILER_ID STREQUAL "AppleClang" OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
if((CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64") OR (NOT CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64"))
    return()
endif()

project(rasm-metal-interop-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_package(OpenImageDenoise CONFIG REQUIRED)
find_library(foundation_framework Foundation NO_CACHE REQUIRED)
find_library(metalfx_framework MetalFX NO_CACHE REQUIRED)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-metal-interop-tests interop_test.mm)
target_link_libraries(rasm-metal-interop-tests PRIVATE rasm-metal rasm-test-catch2-main "${metalfx_framework}" "${foundation_framework}")
set_target_properties(rasm-metal-interop-tests PROPERTIES BUILD_RPATH "$<TARGET_FILE_DIR:OpenImageDenoise::OpenImageDenoise>")
catch_discover_tests(rasm-metal-interop-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-metal-interop-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 60)
