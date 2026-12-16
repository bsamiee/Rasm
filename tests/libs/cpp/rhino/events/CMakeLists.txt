if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-events-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-events-tests watchers_test.mm)
target_link_libraries(
    rasm-rhino-events-tests
    PRIVATE magic_enum::magic_enum rasm-rhino-abi rasm-rhino-document-fixture rasm-rhino-objects rhino_sdk_cpp::OpenImageIO
)
target_link_options(rasm-rhino-events-tests PRIVATE "SHELL:-framework Foundation" "SHELL:-framework CoreFoundation")
set_target_properties(rasm-rhino-events-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-events-tests)
catch2_suite(rasm-rhino-events-tests TIMEOUT 30)
