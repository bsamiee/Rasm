project(rasm-materials-baking-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_executable(${PROJECT_NAME} SOURCES "*_test.mm" LIBRARIES rasm-material-shaders rasm-test-material LISTING material_listing)
discover_metal_cases(${PROJECT_NAME} SPEC "[refusals]" FIXTURES_SETUP refusals TIMEOUT 1800)
discover_metal_cases(
    ${PROJECT_NAME}
    SPEC "[ends]"
    FIXTURES_SETUP
    ends
    FIXTURES_REQUIRED
    refusals
    TIMEOUT
    1800
)
discover_metal_cases(${PROJECT_NAME} SPEC "[sweep]" FIXTURES_REQUIRED ends TIMEOUT 7200)
discover_metal_cases(${PROJECT_NAME} SPEC "~[refusals]~[ends]~[sweep]" FIXTURES_REQUIRED ends TIMEOUT 1800)
