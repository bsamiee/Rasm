if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2-main OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-modeling-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-modeling-tests modeling_cages_test.mm)
target_link_libraries(
    rasm-rhino-modeling-tests
    PRIVATE rasm-rhino rasm-test-catch2-main magic_enum::magic_enum rhino_sdk_cpp::RhCore rhino_sdk_cpp::OpenImageIO
)
set_target_properties(rasm-rhino-modeling-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-modeling-tests)
rasm_test(rasm-rhino-modeling-tests TIMEOUT 30)
