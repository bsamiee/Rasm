project(rasm-rhino-interactive-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CASES]

add_rhino_suite(${PROJECT_NAME} LIBRARIES rasm-rhino-scene-fixture rasm-rhino-objects rhino_sdk_cpp::RhMaterialEditor)

# --- [FUZZING]

fuzz_suite(rasm-rhino-interactive-fuzzer scene/lists_fuzzer.mm LIBRARIES rasm-rhino-scene-fixture rasm-rhino-objects rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::OpenImageIO)
