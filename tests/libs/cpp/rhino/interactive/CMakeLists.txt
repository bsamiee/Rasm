if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-interactive-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(compiler-rt REQUIRED COMPONENTS fuzzer)

# --- [TARGETS] --------------------------------------------------------------------------

set_source_files_properties(list_validation_fuzzer.cpp PROPERTIES LANGUAGE OBJCXX)
add_library(rasm-rhino-interactive-model OBJECT list_validation_fuzzer.cpp)
target_link_libraries(
    rasm-rhino-interactive-model
    PRIVATE compiler-rt::fuzzer
    PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
target_compile_definitions(rasm-rhino-interactive-model PUBLIC "$<TARGET_PROPERTY:rasm-rhino,INTERFACE_COMPILE_DEFINITIONS>")
reuse_rhino_headers(rasm-rhino-interactive-model)

add_executable(rasm-rhino-interactive-tests list_validation_test.mm evaluations_formats_test.mm hosts_test.mm edge_slides_test.mm)
target_compile_definitions(rasm-rhino-interactive-tests PRIVATE RASM_LIST_VALIDATION_SEED_CORPUS="${CMAKE_CURRENT_SOURCE_DIR}/list_validation_fuzzer_seed_corpus")
target_link_libraries(rasm-rhino-interactive-tests PRIVATE rasm-rhino-interactive-model rasm-rhino-objects rhino_sdk_cpp::OpenImageIO)
set_target_properties(rasm-rhino-interactive-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-interactive-tests)
rasm_test(rasm-rhino-interactive-tests TIMEOUT 30)

rasm_fuzz_test(
    rasm-rhino-interactive-fuzzer
    SEEDS "${CMAKE_CURRENT_SOURCE_DIR}/list_validation_fuzzer_seed_corpus"
    LIBRARIES rasm-rhino-interactive-model rasm-rhino-objects rhino_sdk_cpp::OpenImageIO
)
