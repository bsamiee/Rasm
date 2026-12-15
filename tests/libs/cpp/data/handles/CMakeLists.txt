if(NOT TARGET rasm-handles OR NOT TARGET rasm-test-catch2-main)
    return()
endif()

project(rasm-handles-tests LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(compiler-rt REQUIRED COMPONENTS fuzzer)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-handles-model OBJECT handles_fuzzer.cpp)
target_sources(rasm-handles-model PRIVATE FILE_SET private_headers TYPE HEADERS FILES test_pool.hpp)
target_link_libraries(rasm-handles-model PRIVATE rasm-handles magic_enum::magic_enum compiler-rt::fuzzer)

add_executable(rasm-handles-tests handles_test.cpp)
target_compile_definitions(rasm-handles-tests PRIVATE RASM_HANDLES_SEED_CORPUS="${CMAKE_CURRENT_SOURCE_DIR}/handles_fuzzer_seed_corpus")
target_link_libraries(rasm-handles-tests PRIVATE rasm-handles rasm-handles-model rasm-test-catch2-main)
rasm_test(rasm-handles-tests)

rasm_fuzz_test(rasm-handles-fuzzer SEEDS "${CMAKE_CURRENT_SOURCE_DIR}/handles_fuzzer_seed_corpus" LIBRARIES rasm-handles-model OPTIONS -max_len=64 -rss_limit_mb=0 -malloc_limit_mb=2048)
