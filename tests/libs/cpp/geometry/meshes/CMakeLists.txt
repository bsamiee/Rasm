project(rasm-meshes-tests LANGUAGES CXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_suite(${PROJECT_NAME} LIBRARIES rasm-test-meshes)
test_package(rasm-meshes)
