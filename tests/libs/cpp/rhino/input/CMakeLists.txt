project(rasm-rhino-input-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(edge_slides_test.mm guides_test.mm gumball/drags_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-rhino-scene-fixture rasm-rhino-objects rhino_sdk_cpp::RhMaterialEditor Boost::scope)
