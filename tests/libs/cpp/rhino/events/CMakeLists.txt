if(NOT TARGET rasm-rhino-suite OR NOT TARGET rhino_sdk_cpp::OpenImageIO)
    return()
endif()

project(rasm-rhino-events-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_rhino_suite(watchers_test.mm)
target_link_libraries(${PROJECT_NAME} PRIVATE magic_enum::magic_enum rasm-rhino-abi rasm-rhino-objects)
catch2_suite(${PROJECT_NAME} TIMEOUT 30)
