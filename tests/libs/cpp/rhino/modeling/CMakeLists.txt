if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-modeling-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-modeling-tests modeling_cages_test.mm)
target_link_libraries(
    rasm-rhino-modeling-tests
    PRIVATE rasm-rhino rasm-test-catch2 magic_enum::magic_enum rhino_sdk_cpp::RhCore rhino_sdk_cpp::OpenImageIO
)
set_target_properties(rasm-rhino-modeling-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
target_precompile_headers(rasm-rhino-modeling-tests REUSE_FROM rasm-rhino-core)
rasm_test(rasm-rhino-modeling-tests TIMEOUT 30)
