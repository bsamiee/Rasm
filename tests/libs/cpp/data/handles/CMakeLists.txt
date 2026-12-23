if(NOT TARGET rasm-handles OR NOT TARGET rasm-test-catch2)
    return()
endif()

project(rasm-handles-tests LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(compiler-rt REQUIRED COMPONENTS fuzzer)

# --- [FIXTURES] -------------------------------------------------------------------------

add_library(rasm-handles-model OBJECT slot_map_fuzzer.cpp)
target_sources(rasm-handles-model PRIVATE FILE_SET HEADERS FILES slot_map_fuzzer.hpp)
target_link_libraries(rasm-handles-model PRIVATE rasm-handles magic_enum::magic_enum compiler-rt::fuzzer)

set(seed_corpus "${CMAKE_CURRENT_SOURCE_DIR}/slot_map_fuzzer_seed_corpus")

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CATCH2]

add_executable(rasm-handles-tests slot_map_test.cpp)
target_compile_definitions(rasm-handles-tests PRIVATE SEED_CORPUS="${seed_corpus}")
target_link_libraries(rasm-handles-tests PRIVATE rasm-handles rasm-handles-model)
catch2_suite(rasm-handles-tests)

# --- [FUZZING]

fuzz_suite(rasm-handles-fuzzer SEEDS "${seed_corpus}" LIBRARIES rasm-handles-model OPTIONS -max_len=512 -rss_limit_mb=0 -malloc_limit_mb=2048)
