project(rasm-materials-baking-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(
    ${PROJECT_NAME}
    LIBRARIES
    rasm-materials
    rasm-test-materials
    rasm-vector
    LISTING
    material_listing
    TIMEOUT 7200
)
test_package(rasm-materials)
