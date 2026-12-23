project(rasm-rhino-events-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(watchers_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE magic_enum::magic_enum rasm-rhino-abi rasm-rhino-objects)
