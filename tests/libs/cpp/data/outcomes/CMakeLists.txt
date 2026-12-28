project(rasm-outcomes-tests LANGUAGES CXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_suite(${PROJECT_NAME} LIBRARIES rasm-outcomes)
test_package(rasm-outcomes)
