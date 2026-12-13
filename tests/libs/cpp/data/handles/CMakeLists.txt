if(NOT TARGET rasm-handles OR NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-handles-tests LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-handles-model OBJECT handles_fuzzer.cpp)
target_sources(rasm-handles-model PRIVATE FILE_SET private_headers TYPE HEADERS FILES test_pool.hpp)
target_link_libraries(rasm-handles-model PRIVATE rasm-handles magic_enum::magic_enum compiler-rt::fuzzer)

add_executable(rasm-handles-tests handles_test.cpp)
target_compile_definitions(rasm-handles-tests PRIVATE RASM_HANDLES_SEED_CORPUS="${CMAKE_CURRENT_SOURCE_DIR}/handles_fuzzer_seed_corpus")
target_link_libraries(rasm-handles-tests PRIVATE rasm-handles rasm-handles-model rasm-test-catch2-main magic_enum::magic_enum)
catch_discover_tests(rasm-handles-tests DISCOVERY_MODE PRE_TEST TEST_PREFIX "rasm-handles-tests::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE)

if("fuzzer-no-link" IN_LIST RASM_SANITIZERS)
    add_executable(rasm-handles-fuzzer)
    target_link_libraries(rasm-handles-fuzzer PRIVATE rasm-handles-model)
    set_target_properties(rasm-handles-fuzzer PROPERTIES LINKER_LANGUAGE CXX)
    target_link_options(rasm-handles-fuzzer PRIVATE -fsanitize=fuzzer)
    add_test(
        NAME rasm-handles-fuzzer
        COMMAND
            rasm-handles-fuzzer -runs=100000 -seed=1 -max_len=64 -rss_limit_mb=0 -malloc_limit_mb=2048 -create_missing_dirs=1
            "-artifact_prefix=${CMAKE_SOURCE_DIR}/.artifacts/crashes/rasm-handles-fuzzer-" "${CMAKE_CURRENT_BINARY_DIR}/rasm-handles-fuzzer_corpus"
            "${CMAKE_CURRENT_SOURCE_DIR}/handles_fuzzer_seed_corpus"
    )
endif()
