project(rasm-rhino-tests)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CASES]

add_rhino_suite(
    ${PROJECT_NAME}
    LIBRARIES
    rasm-rhino-scene-fixture
    rasm-rhino-objects
    rasm-outcomes
    Boost::scope
    magic_enum::magic_enum
)

# --- [FUZZING]

fuzz_suite(rasm-rhino-slot-map-fuzzer slot_map_fuzzer.cpp LIBRARIES "$<COMPILE_ONLY:rasm-rhino-objects>" rasm-outcomes OPTIONS -max_len=512)
fuzz_suite(rasm-rhino-display-lists-fuzzer widgets/lists/display_lists_fuzzer.mm LIBRARIES rasm-rhino-scene-fixture rasm-rhino-objects rhino_sdk_cpp::Runtime)

# --- [PACKAGE]

test_package(rasm-rhino CLIENT client.c RUNTIME rhino_sdk_cpp::Runtime)
