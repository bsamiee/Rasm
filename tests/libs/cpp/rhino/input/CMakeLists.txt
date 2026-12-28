project(rasm-rhino-input-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(${PROJECT_NAME} LIBRARIES rasm-rhino-scene-fixture rasm-rhino-objects rhino_sdk_cpp::RhMaterialEditor)
