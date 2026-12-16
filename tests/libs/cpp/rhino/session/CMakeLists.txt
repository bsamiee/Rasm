if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-session-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-session-tests library_test.mm)
target_compile_definitions(rasm-rhino-session-tests PRIVATE "$<TARGET_PROPERTY:rasm-rhino,INTERFACE_COMPILE_DEFINITIONS>")
target_link_libraries(rasm-rhino-session-tests PRIVATE rasm-rhino-objects rasm-rhino-abi rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::OpenImageIO)
set_target_properties(rasm-rhino-session-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-session-tests)
rasm_test(rasm-rhino-session-tests TIMEOUT 30)
