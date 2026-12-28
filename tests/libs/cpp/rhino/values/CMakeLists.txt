project(rasm-rhino-values-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CASES]

add_folder_executable(
    ${PROJECT_NAME}
    SOURCES "*_test.cpp" "*_test.mm" "*_fuzzer.cpp"
    LIBRARIES "$<COMPILE_ONLY:rasm-rhino-objects>" "$<COMPILE_ONLY:rhino_sdk_cpp::RhCore>" rhino_sdk_cpp::OpenNURBS rhino_sdk_cpp::Runtime
)
target_sources(${PROJECT_NAME} PRIVATE "$<LIST:FILTER,$<TARGET_OBJECTS:rasm-rhino-objects>,INCLUDE,callbacks>")
target_frameworks(${PROJECT_NAME} PRIVATE CoreFoundation Foundation)
reuse_rhino_headers(${PROJECT_NAME})
discover_cases(${PROJECT_NAME})

# --- [FUZZING]

fuzz_suite(rasm-rhino-values-fuzzer slot_map_fuzzer.cpp LIBRARIES "$<COMPILE_ONLY:rasm-rhino-objects>" OPTIONS -max_len=512 -rss_limit_mb=0 -malloc_limit_mb=2048)
