if(NOT TARGET rasm-rhino-abi OR NOT TARGET rasm-test-catch2)
    return()
endif()

project(rasm-rhino-status-tests LANGUAGES CXX)

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-rhino-status-tests arguments_test.cpp)
target_link_libraries(rasm-rhino-status-tests PRIVATE rasm-rhino-abi magic_enum::magic_enum)
catch2_suite(rasm-rhino-status-tests)
