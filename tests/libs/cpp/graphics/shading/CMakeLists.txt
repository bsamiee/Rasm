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

project(rasm-shading-math-tests LANGUAGES C CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
include(Catch)
include("${CMAKE_SOURCE_DIR}/tests/support/cpp/metal/metallib.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

set(library "${CMAKE_CURRENT_BINARY_DIR}/shading_math.metallib")
rasm_test_metallib(rasm-shading-math-tests-metallib "${library}" SOURCES shading_math_probes.metal)
set_source_files_properties(shading_math_probes.metal PROPERTIES LANGUAGE C)
add_executable(rasm-shading-math-tests shading_math_test.mm shading_math_probes.metal)
target_compile_options(rasm-shading-math-tests PRIVATE "$<$<COMPILE_LANGUAGE:C>:-Wpadded>")
target_compile_definitions(rasm-shading-math-tests PRIVATE "RASM_TEST_METALLIB=\"${library}\"")
target_link_libraries(rasm-shading-math-tests PRIVATE rasm-vector-shaders rasm-test-metal rasm-test-catch2 "$<TARGET_FILE:Catch2::Catch2WithMain>")
add_dependencies(rasm-shading-math-tests rasm-shading-math-tests-metallib)
catch_discover_tests(
    rasm-shading-math-tests
    DISCOVERY_MODE PRE_TEST
    EXTRA_ARGS --warn=NoAssertions
    TEST_PREFIX "rasm-shading-math-tests::"
    ADD_TAGS_AS_LABELS
    SKIP_IS_FAILURE
    PROPERTIES TIMEOUT 60 RESOURCE_LOCK rasm_gpu
)
