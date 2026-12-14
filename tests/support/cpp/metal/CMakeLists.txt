if(NOT CMAKE_SYSTEM_NAME STREQUAL "Darwin")
    return()
endif()
if((CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_OSX_ARCHITECTURES STREQUAL "arm64") OR (NOT CMAKE_OSX_ARCHITECTURES AND NOT CMAKE_SYSTEM_PROCESSOR STREQUAL "arm64"))
    return()
endif()

project(rasm-test-metal LANGUAGES CXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-metal-buffer INTERFACE)
target_include_directories(rasm-test-metal-buffer INTERFACE "${CMAKE_CURRENT_SOURCE_DIR}/..")

if(NOT CMAKE_CXX_COMPILER_ID STREQUAL "AppleClang" OR NOT TARGET rasm-imaging-shaders)
    return()
endif()

enable_language(OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_library(metal_framework Metal NO_CACHE REQUIRED)
find_library(foundation_framework Foundation NO_CACHE REQUIRED)
find_library(iokit_framework IOKit NO_CACHE REQUIRED)
include(metallib.cmake)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-metal-compute STATIC compute.mm pipeline_metrics.mm)
target_sources(rasm-test-metal-compute PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES buffer.hpp compute.hpp pipeline_metrics.hpp)
target_link_libraries(rasm-test-metal-compute PRIVATE rasm-imaging-shaders PUBLIC "${metal_framework}" "${foundation_framework}")

if(TARGET rasm-bench)
    add_library(rasm-bench-metal STATIC gpu_case.mm)
    target_sources(rasm-bench-metal PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES gpu_case.hpp)
    target_link_libraries(rasm-bench-metal PRIVATE "${iokit_framework}" PUBLIC rasm-bench rasm-test-metal-compute)
endif()

if(NOT TARGET rasm-test-catch2)
    return()
endif()

add_library(rasm-test-metal STATIC compute_harness.mm)
target_sources(rasm-test-metal PUBLIC FILE_SET HEADERS BASE_DIRS .. FILES compute_harness.hpp)
target_link_libraries(rasm-test-metal PUBLIC rasm-test-metal-compute rasm-test-catch2)

set(probe_library "${CMAKE_CURRENT_BINARY_DIR}/compute.metallib")
rasm_test_metallib(rasm-test-metal-metallib "${probe_library}" SOURCES compute_probe.metal)
add_executable(rasm-test-metal-tests compute_harness_test.mm)
target_sources(rasm-test-metal-tests PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${probe_library}")
target_compile_definitions(rasm-test-metal-tests PRIVATE "RASM_TEST_METALLIB=\"${probe_library}\"")
target_link_libraries(rasm-test-metal-tests PRIVATE rasm-test-metal rasm-test-catch2-main)
add_dependencies(rasm-test-metal-tests rasm-test-metal-metallib)
rasm_test(rasm-test-metal-tests TIMEOUT 60 LOCK rasm_gpu)
