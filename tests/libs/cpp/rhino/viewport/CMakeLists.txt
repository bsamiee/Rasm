if(NOT TARGET rasm-rhino-viewport OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-viewport-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-viewport-tests frames_test.mm)
target_link_libraries(
    rasm-rhino-viewport-tests
    PRIVATE rasm-rhino-viewport rasm-rhino-values magic_enum::magic_enum Boost::scope rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::OpenImageIO
)
set_target_properties(rasm-rhino-viewport-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-viewport-tests)
rasm_test(rasm-rhino-viewport-tests TIMEOUT 30)
