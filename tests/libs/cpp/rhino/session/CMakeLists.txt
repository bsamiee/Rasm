project(rasm-rhino-session-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(library_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino Boost::scope)
