project(rasm-materials-baking-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(
    ${PROJECT_NAME}
    LIBRARIES
    rasm-materials
    rasm-outcomes
    rasm-test-materials
    rasm-vector
    LISTING
    TIMEOUT 7200
)

test_package(rasm-materials)
