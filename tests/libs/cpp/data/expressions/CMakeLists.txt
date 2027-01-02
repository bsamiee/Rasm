project(rasm-expressions-tests LANGUAGES C CXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_suite(${PROJECT_NAME} LIBRARIES rasm-expressions rasm-outcomes)
test_package(rasm-expressions CLIENT client.c)
