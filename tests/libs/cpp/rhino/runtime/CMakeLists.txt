cmake_minimum_required(VERSION 4.5)

if(CMAKE_DISABLE_FIND_PACKAGE_Catch2 OR WIN32)
    return()
endif()

project(rasm-rhino-runtime-tests LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-rhino-runtime-tests pool.test.cpp)
target_include_directories(rasm-rhino-runtime-tests PRIVATE "${CMAKE_SOURCE_DIR}/libs/cpp")
target_link_libraries(rasm-rhino-runtime-tests PRIVATE Catch2::Catch2WithMain magic_enum::magic_enum)
add_test(NAME rasm-rhino-runtime-tests COMMAND rasm-rhino-runtime-tests --warn NoAssertions)

if("fuzzer-no-link" IN_LIST RASM_SANITIZERS)
    add_executable(rasm-rhino-runtime-fuzz pool.fuzz.cpp)
    target_link_options(rasm-rhino-runtime-fuzz PRIVATE -fsanitize=fuzzer)
    add_test(
        NAME rasm-rhino-runtime-fuzz
        COMMAND
            rasm-rhino-runtime-fuzz -runs=100000 -max_len=64 -rss_limit_mb=0 -malloc_limit_mb=2048 -create_missing_dirs=1
            "-artifact_prefix=${CMAKE_SOURCE_DIR}/.artifacts/crashes/rasm-rhino-runtime-fuzz-" "${CMAKE_CURRENT_BINARY_DIR}/corpus" "${CMAKE_CURRENT_SOURCE_DIR}/corpus"
    )
else()
    add_library(rasm-rhino-runtime-fuzz OBJECT pool.fuzz.cpp)
endif()
target_include_directories(rasm-rhino-runtime-fuzz PRIVATE "${CMAKE_SOURCE_DIR}/libs/cpp")
target_link_libraries(rasm-rhino-runtime-fuzz PRIVATE magic_enum::magic_enum)
