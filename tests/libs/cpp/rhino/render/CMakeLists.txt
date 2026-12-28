project(rasm-rhino-render-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(contents_test.mm realtime_test.mm windows_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino Boost::scope rhino_sdk_cpp::RhCore rhino_sdk_cpp::RhMaterialEditor)
