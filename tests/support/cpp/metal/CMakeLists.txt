if(NOT VCPKG_TARGET_TRIPLET MATCHES "^xcode" OR NOT TARGET rasm-imaging-shaders OR (NOT TARGET rasm-bench AND NOT TARGET rasm-test-catch2))
    return()
endif()

project(rasm-test-metal LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")

# --- [TARGETS] --------------------------------------------------------------------------

# --- [COMPUTE]

add_library(rasm-test-metal-compute STATIC compute.mm)
target_sources(rasm-test-metal-compute PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES buffer.hpp compute.hpp)
target_link_libraries(rasm-test-metal-compute PRIVATE rasm-imaging-shaders)
target_frameworks(rasm-test-metal-compute PUBLIC Foundation Metal NEEDED CoreGraphics)

# --- [BENCHMARKS]

if(TARGET rasm-bench)
    add_library(rasm-bench-metal STATIC pipeline_metrics.mm runner.mm)
    target_sources(rasm-bench-metal PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES pipeline_metrics.hpp runner.hpp)
    target_link_libraries(rasm-bench-metal PUBLIC rasm-bench rasm-test-metal-compute)
    target_frameworks(rasm-bench-metal PRIVATE CoreFoundation IOKit)
endif()

if(NOT TARGET rasm-test-catch2)
    return()
endif()

# --- [HARNESS]

add_library(rasm-test-metal INTERFACE)
target_sources(rasm-test-metal INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES compute_harness.hpp image.hpp)
set_source_files_properties(compute_harness.hpp image.hpp PROPERTIES LANGUAGE OBJCXX)
target_link_libraries(rasm-test-metal INTERFACE rasm-test-metal-compute rasm-test-catch2 rasm-shading)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-test-metal-tests compute_test.mm)
target_link_libraries(rasm-test-metal-tests PRIVATE rasm-test-metal)
target_metallib(rasm-test-metal-tests DEFINITION TEST_METALLIB SOURCES compute_probe.metal)
catch2_suite(rasm-test-metal-tests GPU TIMEOUT 60)
