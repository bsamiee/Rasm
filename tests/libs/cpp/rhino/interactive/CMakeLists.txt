if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-interactive-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(compiler-rt REQUIRED COMPONENTS fuzzer)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-interactive-model OBJECT scene/lists_fuzzer.mm)
target_sources(rasm-rhino-interactive-model PRIVATE FILE_SET HEADERS FILES scene/lists_fuzzer.hpp)
target_link_libraries(
    rasm-rhino-interactive-model
    PRIVATE compiler-rt::fuzzer
    PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
target_compile_definitions(rasm-rhino-interactive-model PUBLIC "$<TARGET_PROPERTY:rasm-rhino,INTERFACE_COMPILE_DEFINITIONS>")
reuse_rhino_headers(rasm-rhino-interactive-model)

add_executable(
    rasm-rhino-interactive-tests
    gestures/edge_slides_test.mm
    gestures/inputs_test.mm
    gestures/magnets_test.mm
    gumball_test.mm
    hosts/entries_test.mm
    hosts/grips_test.mm
    hosts/hosts_test.mm
    hosts/overlay_test.mm
    scene/evaluations_test.mm
    scene/formats_test.mm
    scene/labels_test.mm
    scene/lists_test.mm
    scene/primitive_builds_test.mm
    scene/primitive_picking_test.mm
    scene/programs_test.mm
)
target_compile_definitions(rasm-rhino-interactive-tests PRIVATE DISPLAY_LIST_CORPUS="${CMAKE_CURRENT_SOURCE_DIR}/scene/lists_fuzzer_seed_corpus")
target_link_libraries(rasm-rhino-interactive-tests PRIVATE rasm-rhino-suite rasm-rhino-scene-fixture rasm-rhino-interactive-model rasm-rhino-objects rhino_sdk_cpp::OpenImageIO)
set_target_properties(rasm-rhino-interactive-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-interactive-tests)
catch2_suite(rasm-rhino-interactive-tests TIMEOUT 30)

fuzz_suite(rasm-rhino-interactive-fuzzer SEEDS "${CMAKE_CURRENT_SOURCE_DIR}/scene/lists_fuzzer_seed_corpus" LIBRARIES rasm-rhino-interactive-model rasm-rhino-objects rhino_sdk_cpp::OpenImageIO)
