project(rasm-rhino-tests LANGUAGES C CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CASES]

add_rhino_suite(${PROJECT_NAME} LIBRARIES rasm-rhino-scene-fixture rasm-rhino-objects)

# --- [FUZZING]

fuzz_suite(rasm-rhino-slot-map-fuzzer slot_map_fuzzer.cpp LIBRARIES "$<COMPILE_ONLY:rasm-rhino-objects>" OPTIONS -max_len=512 -rss_limit_mb=0 -malloc_limit_mb=2048)
fuzz_suite(rasm-rhino-lists-fuzzer widgets/drawing/lists_fuzzer.mm LIBRARIES rasm-rhino-scene-fixture rasm-rhino-objects rhino_sdk_cpp::OpenImageIO)

# --- [PACKAGE]

test_package(
    rasm-rhino
    CLIENT client.c
    HOST rhino_sdk_cpp::RhCore rhino_sdk_cpp::OpenNURBS rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::RhCommon
    RUNTIME rhino_sdk_cpp::Runtime rhino_sdk_cpp::OpenImageIO
)
