if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2-main OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-display-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

set_source_files_properties(list_validation_fuzzer.cpp PROPERTIES LANGUAGE OBJCXX)
add_library(rasm-rhino-display-model OBJECT list_validation_fuzzer.cpp)
target_link_libraries(
    rasm-rhino-display-model
    PRIVATE compiler-rt::fuzzer
    PUBLIC rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor magic_enum::magic_enum Boost::scope unordered_dense::unordered_dense
)
target_compile_definitions(rasm-rhino-display-model PUBLIC "$<TARGET_PROPERTY:rasm-rhino,INTERFACE_COMPILE_DEFINITIONS>")
target_precompile_headers(rasm-rhino-display-model REUSE_FROM rasm-rhino-core)

add_executable(rasm-rhino-display-tests list_validation_test.mm evaluations_formats_test.mm frames_hit_testing_test.mm)
target_compile_definitions(rasm-rhino-display-tests PRIVATE RASM_LIST_VALIDATION_SEED_CORPUS="${CMAKE_CURRENT_SOURCE_DIR}/list_validation_fuzzer_seed_corpus")
target_link_libraries(rasm-rhino-display-tests PRIVATE rasm-rhino-display-model rasm-rhino-objects rasm-test-catch2-main rhino_sdk_cpp::OpenImageIO)
set_target_properties(rasm-rhino-display-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
target_precompile_headers(rasm-rhino-display-tests REUSE_FROM rasm-rhino-core)
rasm_test(rasm-rhino-display-tests TIMEOUT 30)

if("fuzzer-no-link" IN_LIST TOOLCHAIN_SANITIZERS)
    add_executable(rasm-rhino-display-fuzzer)
    target_link_libraries(rasm-rhino-display-fuzzer PRIVATE rasm-rhino-display-model rasm-rhino-objects rhino_sdk_cpp::OpenImageIO)
    set_target_properties(rasm-rhino-display-fuzzer PROPERTIES LINKER_LANGUAGE OBJCXX)
    target_link_options(rasm-rhino-display-fuzzer PRIVATE -fsanitize=fuzzer)
    add_test(
        NAME rasm-rhino-display-fuzzer
        COMMAND
            rasm-rhino-display-fuzzer -runs=100000 -seed=1 -create_missing_dirs=1 "${CMAKE_CURRENT_BINARY_DIR}/list_validation_fuzzer_corpus"
            "${CMAKE_CURRENT_SOURCE_DIR}/list_validation_fuzzer_seed_corpus"
    )
endif()
