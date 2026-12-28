project(rasm-scheduling-abi-tests LANGUAGES CXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_suite(${PROJECT_NAME} LIBRARIES rasm-scheduling-abi)
test_package(rasm-scheduling-abi CLIENT client.c)
