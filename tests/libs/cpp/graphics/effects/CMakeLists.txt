project(rasm-effects-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-effects rasm-imaging TIMEOUT 120)
