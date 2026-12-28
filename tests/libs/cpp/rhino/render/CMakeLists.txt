project(rasm-rhino-render-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(${PROJECT_NAME} LIBRARIES rasm-rhino rhino_sdk_cpp::RhMaterialEditor)
