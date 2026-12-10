if(NOT APPLE OR NOT CMAKE_CXX_COMPILER_ID STREQUAL "AppleClang" OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()
if(CMAKE_OSX_ARCHITECTURES)
    if(NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64")
        return()
    endif()
elseif(NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64")
    return()
endif()

project(rasm-test-metal LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_library(metal_framework Metal NO_CACHE REQUIRED)
find_library(foundation_framework Foundation NO_CACHE REQUIRED)
find_package(Catch2 3 CONFIG REQUIRED)
include(Catch)
include(metallib.cmake)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-metal STATIC compute_harness.mm)
target_sources(rasm-test-metal PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES compute_harness.hpp)
target_link_libraries(rasm-test-metal PUBLIC "${metal_framework}" "${foundation_framework}")

set(probe_library "${CMAKE_CURRENT_BINARY_DIR}/compute.metallib")
rasm_test_metallib(rasm-test-metal-metallib "${probe_library}" SOURCES compute_probe.metal)
add_executable(rasm-test-metal-tests compute_harness_test.mm)
target_compile_definitions(rasm-test-metal-tests PRIVATE "RASM_TEST_METALLIB=\"${probe_library}\"")
target_link_libraries(rasm-test-metal-tests PRIVATE rasm-test-metal Catch2::Catch2WithMain)
add_dependencies(rasm-test-metal-tests rasm-test-metal-metallib)
catch_discover_tests(
    rasm-test-metal-tests
    DISCOVERY_MODE PRE_TEST
    EXTRA_ARGS --warn=NoAssertions
    TEST_PREFIX "rasm-test-metal-tests::"
    ADD_TAGS_AS_LABELS
    SKIP_IS_FAILURE
    PROPERTIES TIMEOUT 60 RESOURCE_LOCK rasm_gpu
)
