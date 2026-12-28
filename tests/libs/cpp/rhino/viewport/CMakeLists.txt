project(rasm-rhino-viewport-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(frames_test.mm scenes_test.mm views_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino magic_enum::magic_enum Boost::scope rhino_sdk_cpp::RhCore)
