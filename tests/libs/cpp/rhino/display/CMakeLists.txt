if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2-main OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-display-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(compiler-rt REQUIRED COMPONENTS fuzzer)

# --- [TARGETS] --------------------------------------------------------------------------

set_source_files_properties(list_validation_fuzzer.cpp PROPERTIES LANGUAGE OBJCXX)
add_library(rasm-rhino-display-model OBJECT list_validation_fuzzer.cpp)
target_link_libraries(
    rasm-rhino-display-model
    PRIVATE compiler-rt::fuzzer
    PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
target_compile_definitions(rasm-rhino-display-model PUBLIC "$<TARGET_PROPERTY:rasm-rhino,INTERFACE_COMPILE_DEFINITIONS>")
reuse_rhino_headers(rasm-rhino-display-model)

add_executable(rasm-rhino-display-tests list_validation_test.mm evaluations_formats_test.mm frames_hit_testing_test.mm)
target_compile_definitions(rasm-rhino-display-tests PRIVATE RASM_LIST_VALIDATION_SEED_CORPUS="${CMAKE_CURRENT_SOURCE_DIR}/list_validation_fuzzer_seed_corpus")
target_link_libraries(rasm-rhino-display-tests PRIVATE rasm-rhino-display-model rasm-rhino-objects rasm-test-catch2-main rhino_sdk_cpp::OpenImageIO)
set_target_properties(rasm-rhino-display-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-display-tests)
rasm_test(rasm-rhino-display-tests TIMEOUT 30)

rasm_fuzz_test(rasm-rhino-display-fuzzer SEEDS "${CMAKE_CURRENT_SOURCE_DIR}/list_validation_fuzzer_seed_corpus" LIBRARIES rasm-rhino-display-model rasm-rhino-objects rhino_sdk_cpp::OpenImageIO)
