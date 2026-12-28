project(rasm-handles-tests LANGUAGES CXX)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CASES]

add_suite(${PROJECT_NAME} LIBRARIES rasm-handles)

# --- [FUZZING]

fuzz_suite(rasm-handles-fuzzer slot_map_fuzzer.cpp LIBRARIES rasm-handles OPTIONS -max_len=512 -rss_limit_mb=0 -malloc_limit_mb=2048)
