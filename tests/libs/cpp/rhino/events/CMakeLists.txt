if(NOT TARGET rasm-rhino-events OR NOT TARGET rasm-test-catch2-main OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-events-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-events-tests watcher_lifecycle_test.mm)
target_link_libraries(
    rasm-rhino-events-tests
    PRIVATE rasm-rhino-events rasm-rhino-core rasm-test-catch2-main magic_enum::magic_enum rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::OpenImageIO
)
target_link_options(rasm-rhino-events-tests PRIVATE "SHELL:-framework Foundation" "SHELL:-framework CoreFoundation")
set_target_properties(rasm-rhino-events-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
target_precompile_headers(rasm-rhino-events-tests REUSE_FROM rasm-rhino-core)
rasm_test(rasm-rhino-events-tests TIMEOUT 30)
