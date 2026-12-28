project(rasm-test-metal LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(metallib)

# --- [TARGETS] --------------------------------------------------------------------------

# --- [COMPUTE]

add_library(rasm-test-metal-compute STATIC compute.mm)
target_sources(rasm-test-metal-compute PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES buffer.hpp compute.hpp)
target_link_libraries(rasm-test-metal-compute PUBLIC rasm-outcomes PRIVATE rasm-imaging)
target_frameworks(rasm-test-metal-compute PUBLIC Foundation Metal NEEDED CoreGraphics)

# --- [BENCHMARKS]

add_library(rasm-bench-metal STATIC runner.mm)
target_sources(rasm-bench-metal PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES runner.hpp)
target_link_libraries(rasm-bench-metal PUBLIC rasm-bench rasm-graphics rasm-test-metal-compute PRIVATE rasm-scheduling)
target_frameworks(rasm-bench-metal PRIVATE CoreFoundation IOKit)
target_compile_definitions(rasm-bench-metal PRIVATE "GRAPHICS_SHADERS=\"$<TARGET_FILE_DIR:rasm-graphics>/rasm-graphics.metallib\"")

# --- [HARNESS]

add_library(rasm-test-metal INTERFACE)
target_sources(rasm-test-metal INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES chains.hpp compute_harness.hpp image.hpp)
set_source_files_properties(compute_harness.hpp image.hpp PROPERTIES LANGUAGE OBJCXX)
target_link_libraries(rasm-test-metal INTERFACE rasm-test-metal-compute rasm-test-catch2 rasm-shading)

add_library(rasm-test-operations INTERFACE)
target_sources(rasm-test-operations INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES operation.hpp pictures.hpp)
set_source_files_properties(operation.hpp pictures.hpp PROPERTIES LANGUAGE OBJCXX)
target_link_libraries(rasm-test-operations INTERFACE rasm-test-metal rasm-graphics)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EXECUTABLES]

function(add_metal_executable target)
    cmake_parse_arguments(PARSE_ARGN metal "" "LISTING" "LIBRARIES;OPTIONS")
    add_folder_executable(${target} LIBRARIES ${metal_LIBRARIES})
    file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.metal")
    set(kernels "")
    set(providers "")
    foreach(library IN LISTS metal_LIBRARIES)
        get_property(provided TARGET ${library} PROPERTY SOURCE_SET_kernels)
        if(TARGET ${library}_metallib)
            string(REGEX REPLACE "^[^-]+-" "" shaders "${library}_shaders")
            string(MAKE_C_IDENTIFIER "${shaders}" shaders)
            string(TOUPPER "${shaders}" shaders)
            target_compile_definitions(${target} PRIVATE "${shaders}=\"$<TARGET_FILE_DIR:${library}>/${library}.metallib\"")
        elseif(provided)
            list(APPEND kernels ${provided})
            list(APPEND providers ${library})
        endif()
    endforeach()
    set(listing "")
    if(metal_LISTING)
        set(listing LISTING ${metal_LISTING} INTERFACE ${units})
    endif()
    if(units)
        target_metallib(${target} SOURCES ${units} ${kernels} INCLUDE_TARGETS ${metal_LIBRARIES} OPTIONS ${metal_OPTIONS} ${listing})
    elseif(providers)
        target_metallib(${target} INCLUDE_TARGETS ${providers} OPTIONS ${metal_OPTIONS})
    endif()
endfunction()

function(add_metal_benchmark target)
    add_metal_executable(${target} ${ARGN})
    target_link_libraries(${target} PRIVATE rasm-bench-metal)
endfunction()

# --- [CASES]

function(discover_metal_cases target)
    target_link_libraries(${target} PRIVATE rasm-test-metal)
    string(JOIN [=[\\\\$<SEMICOLON>]=] validation MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1)
    set(ends "${target}::ends")
    discover_cases(
        ${target}
        SPEC "[ends]"
        RESOURCE_LOCK
        gpu
        FIXTURES_SETUP
        "${ends}"
        ${ARGN}
    )
    discover_cases(
        ${target}
        SPEC "~[ends][native]"
        RESOURCE_LOCK
        gpu
        FIXTURES_REQUIRED
        "${ends}"
        ${ARGN}
    )
    discover_cases(
        ${target}
        SPEC "~[ends]~[native]"
        RESOURCE_LOCK
        gpu
        FIXTURES_REQUIRED
        "${ends}"
        ENVIRONMENT
        "${validation}"
        ${ARGN}
    )
endfunction()

function(add_metal_suite target)
    cmake_parse_arguments(PARSE_ARGN suite "" "TIMEOUT" "")
    add_metal_executable(${target} ${suite_UNPARSED_ARGUMENTS})
    if(NOT CMAKE_DISABLE_PRECOMPILE_HEADERS)
        target_precompile_headers(${target} REUSE_FROM rasm-test-metal-tests)
        get_property(units TARGET ${target} PROPERTY SOURCES)
        list(FILTER units INCLUDE REGEX "[.]cpp$")
        set_source_files_properties(${units} PROPERTIES SKIP_PRECOMPILE_HEADERS ON)
    endif()
    set(limit ${suite_TIMEOUT})
    list(TRANSFORM limit PREPEND "TIMEOUT;")
    discover_metal_cases(${target} ${limit})
endfunction()

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-test-metal-tests compute_test.mm)
target_metallib(rasm-test-metal-tests SOURCES compute_probe.metal)
discover_metal_cases(rasm-test-metal-tests)
target_precompile_headers(
    rasm-test-metal-tests
    PRIVATE
        <Metal/MTLPixelFormat.h>
        <Metal/MTLTexture.h>
        <Metal/MTLTypes.h>
        <catch2/catch_test_macros.hpp>
        <catch2/generators/catch_generators.hpp>
        <catch2/matchers/catch_matchers_range_equals.hpp>
        <algorithm>
        <array>
        <bit>
        <cmath>
        <concepts>
        <cstddef>
        <cstdint>
        <expected>
        <format>
        <functional>
        <initializer_list>
        <optional>
        <ranges>
        <source_location>
        <span>
        <string>
        <utility>
        <variant>
        <vector>
)
