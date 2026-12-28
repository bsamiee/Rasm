project(rasm-scheduling-tests LANGUAGES CXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_suite(rasm-scheduling-abi-tests LIBRARIES rasm-scheduling-abi)
if(TARGET rasm-scheduling)
    add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-scheduling rasm-scheduling-abi rasm-test-operations)
endif()
test_package(rasm-scheduling)
