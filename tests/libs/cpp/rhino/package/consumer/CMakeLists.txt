cmake_minimum_required(VERSION 4.5)

project(rasm-rhino-consumer LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(consumer)

# --- [TESTS] ----------------------------------------------------------------------------

test_consumer(rasm-rhino SYMBOLS rasm_rhino_)

if(rhino_runtime_link_options)
    foreach(extension IN ITEMS c cpp)
        set(target "bad_digest_${extension}")
        set(source "${CMAKE_CURRENT_BINARY_DIR}/bad_digest.${extension}")
        configure_file("bad_digest.c" "${source}" COPYONLY)
        add_executable(${target} "${source}")
        target_link_libraries(${target} PRIVATE rasm-rhino::rasm-rhino)
        target_link_options(${target} PRIVATE ${rhino_runtime_link_options})
        add_test(NAME ${target} COMMAND ${target})
        set_tests_properties(${target} PROPERTIES TIMEOUT 120)
    endforeach()
endif()
