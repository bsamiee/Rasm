if(NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT TARGET rasm-rhino-runtime)
    return()
endif()

project(rasm-rhino-runtime-tests LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-rhino-runtime-tests handles_test.cpp)
target_link_libraries(rasm-rhino-runtime-tests PRIVATE rasm-rhino-runtime Catch2::Catch2WithMain magic_enum::magic_enum)
add_test(NAME rasm-rhino-runtime-tests COMMAND rasm-rhino-runtime-tests --warn NoAssertions)

set(fuzzer rasm-rhino-runtime-handles-fuzzer)
if("fuzzer-no-link" IN_LIST RASM_SANITIZERS)
    add_executable(${fuzzer} handles_fuzzer.cpp)
    target_link_options(${fuzzer} PRIVATE -fsanitize=fuzzer)
    add_test(
        NAME ${fuzzer}
        COMMAND
            ${fuzzer} -runs=100000 -max_len=64 -rss_limit_mb=0 -malloc_limit_mb=2048 -create_missing_dirs=1 "-artifact_prefix=${CMAKE_SOURCE_DIR}/.artifacts/crashes/${fuzzer}-"
            "${CMAKE_CURRENT_BINARY_DIR}/${fuzzer}_corpus" "${CMAKE_CURRENT_SOURCE_DIR}/handles_fuzzer_seed_corpus"
    )
else()
    add_library(${fuzzer} OBJECT handles_fuzzer.cpp)
endif()
target_link_libraries(${fuzzer} PRIVATE rasm-rhino-runtime magic_enum::magic_enum)
