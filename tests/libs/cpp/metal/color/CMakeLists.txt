if(NOT APPLE OR NOT CMAKE_CXX_COMPILER_ID STREQUAL "AppleClang" OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
if(CMAKE_OSX_ARCHITECTURES)
    if(NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64")
        return()
    endif()
elseif(NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64")
    return()
endif()

project(rasm-metal-color-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
include(Catch)
include("${CMAKE_SOURCE_DIR}/tests/support/cpp/metal/metallib.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

set(probe_library "${CMAKE_CURRENT_BINARY_DIR}/color_pipeline.metallib")
rasm_test_metallib(rasm-metal-color-metallib "${probe_library}" SOURCES color_pipeline_probes.metal "${CMAKE_SOURCE_DIR}/libs/cpp/metal/shaders/compute/color/composite.metal")
add_executable(rasm-metal-color-tests color_pipeline_test.mm)
target_compile_definitions(rasm-metal-color-tests PRIVATE "RASM_TEST_METALLIB=\"${probe_library}\"")
target_link_libraries(rasm-metal-color-tests PRIVATE rasm-test-metal rasm-test-catch2-main rasm-metal-shaders magic_enum::magic_enum)
add_dependencies(rasm-metal-color-tests rasm-metal-color-metallib)
catch_discover_tests(rasm-metal-color-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-metal-color-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES TIMEOUT 60 RESOURCE_LOCK rasm_gpu)
