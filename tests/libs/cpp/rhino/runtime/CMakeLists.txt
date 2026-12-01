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
target_include_directories(rasm-rhino-runtime SYSTEM INTERFACE "${CMAKE_SOURCE_DIR}/libs/cpp/rhino")
add_executable(rasm-rhino-runtime-tests handles.test.cpp decoding.test.cpp)
target_link_libraries(rasm-rhino-runtime-tests PRIVATE rasm-rhino-runtime Catch2::Catch2WithMain)

# --- [TESTS] ----------------------------------------------------------------------------

catch_discover_tests(rasm-rhino-runtime-tests)
add_reject_tests(rasm-rhino-runtime-reject SOURCE reject.cpp LIBRARIES rasm-rhino-runtime)
add_fuzz_test(rasm-rhino-runtime-fuzz CORPUS corpus RUNS 200000 SOURCES pool.fuzz.cpp LIBRARIES rasm-rhino-runtime)
