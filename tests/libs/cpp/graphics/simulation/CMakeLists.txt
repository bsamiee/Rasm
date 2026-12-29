project(rasm-simulation-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-simulation rasm-test-operations TIMEOUT 120)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-scheduling-abi)
test_package(rasm-simulation)
