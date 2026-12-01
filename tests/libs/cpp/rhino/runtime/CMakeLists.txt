cmake_minimum_required(VERSION 4.5)

if(CMAKE_DISABLE_FIND_PACKAGE_Catch2)
    return()
endif()

project(rasm-rhino-runtime-tests LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 REQUIRED)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-runtime INTERFACE)
target_sources(
    rasm-rhino-runtime
    INTERFACE
        FILE_SET HEADERS
            BASE_DIRS "${CMAKE_SOURCE_DIR}/libs/cpp"
            FILES
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/callbacks.hpp"
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/decoding.hpp"
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/handles.hpp"
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/runtime.h"
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/status.hpp"
)

# --- [TESTS] ----------------------------------------------------------------------------

add_catch_tests(rasm-rhino-runtime-tests SOURCES handles.test.cpp decoding.test.cpp LIBRARIES rasm-rhino-runtime)
add_reject_tests(rasm-rhino-runtime-reject SOURCE reject.cpp LIBRARIES rasm-rhino-runtime)
add_fuzz_test(rasm-rhino-runtime-fuzz CORPUS corpus RUNS 200000 SOURCES pool.fuzz.cpp LIBRARIES rasm-rhino-runtime)
