cmake_minimum_required(VERSION 4.5)

if(NOT TARGET rasm-rhino)
    return()
endif()

project(rasm-rhino-package-tests LANGUAGES C)

# --- [TESTS] ----------------------------------------------------------------------------

add_consumer_test(rasm-rhino-consumer PACKAGE rasm-rhino SOURCE consumer)
if(NOT RASM_SANITIZERS)
    add_mach_o_tests(rasm-rhino TARGET rasm-rhino)
endif()
