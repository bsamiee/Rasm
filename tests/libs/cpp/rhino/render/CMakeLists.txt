if(NOT TARGET rasm-rhino OR NOT TARGET rasm-test-catch2 OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-render-tests LANGUAGES CXX OBJCXX)

# --- [TARGETS] --------------------------------------------------------------------------

add_executable(rasm-rhino-render-tests contents_test.mm windows_test.mm)
target_link_libraries(
    rasm-rhino-render-tests
    PRIVATE rasm-rhino-suite rasm-rhino Boost::scope rhino_sdk_cpp::RhCore rhino_sdk_cpp::RhMaterialEditor rhino_sdk_cpp::OpenImageIO
)
set_target_properties(rasm-rhino-render-tests PROPERTIES LINKER_LANGUAGE OBJCXX)
reuse_rhino_headers(rasm-rhino-render-tests)
catch2_suite(rasm-rhino-render-tests TIMEOUT 30)
