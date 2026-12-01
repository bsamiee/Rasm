cmake_minimum_required(VERSION 4.5)

if(NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-rhino-package-tests LANGUAGES C)

# --- [TESTS] ----------------------------------------------------------------------------

add_consumer_test(rasm-rhino-consumer PACKAGE rasm-rhino SOURCE consumer)
set_tests_properties(rasm-rhino-consumer PROPERTIES PASS_REGULAR_EXPRESSION "find_package could not find rhino_sdk_cpp, required by rasm-rhino")
