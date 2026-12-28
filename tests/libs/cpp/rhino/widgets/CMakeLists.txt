project(rasm-rhino-widgets-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(compiler-rt REQUIRED GLOBAL COMPONENTS fuzzer)

# --- [FIXTURES] -------------------------------------------------------------------------

add_library(rasm-rhino-widgets-model OBJECT drawing/lists_fuzzer.mm)
target_sources(rasm-rhino-widgets-model PRIVATE FILE_SET HEADERS FILES drawing/lists_fuzzer.hpp)
target_link_libraries(
    rasm-rhino-widgets-model
    PRIVATE compiler-rt::fuzzer
    PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
reuse_rhino_headers(rasm-rhino-widgets-model)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CATCH2]

add_rhino_suite(
    drawing/evaluations_test.mm
    drawing/formats_test.mm
    drawing/labels_test.mm
    drawing/lists_test.mm
    drawing/primitive_builds_test.mm
    drawing/primitive_picking_test.mm
    drawing/programs_test.mm
    hosts/entries_test.mm
    hosts/grips_test.mm
    hosts/hosts_test.mm
    hosts/overlay_test.mm
    interaction/magnets_test.mm
)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino-scene-fixture rasm-rhino-widgets-model rasm-rhino-objects)

# --- [FUZZING]

fuzz_suite(rasm-rhino-widgets-fuzzer SEEDS "${CMAKE_CURRENT_SOURCE_DIR}/drawing/lists_fuzzer_seed_corpus" LIBRARIES rasm-rhino-widgets-model rasm-rhino-objects rhino_sdk_cpp::OpenImageIO)
