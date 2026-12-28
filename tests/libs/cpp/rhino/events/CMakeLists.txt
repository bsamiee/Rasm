project(rasm-rhino-events-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(${PROJECT_NAME} LIBRARIES rasm-rhino-objects)
