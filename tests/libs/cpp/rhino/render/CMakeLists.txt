if(NOT TARGET rasm-rhino-render OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-render-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-render-tests channels_test.mm)
target_link_libraries(
    rasm-rhino-render-tests
    PRIVATE rasm-rhino-render rasm-rhino-values magic_enum::magic_enum rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::OpenImageIO
)
target_link_options(rasm-rhino-render-tests PRIVATE "SHELL:-framework Foundation" "SHELL:-framework CoreFoundation" "SHELL:-framework Accelerate")
set_target_properties(rasm-rhino-render-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-render-tests)
rasm_test(rasm-rhino-render-tests TIMEOUT 30)
