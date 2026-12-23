cmake_minimum_required(VERSION 4.5)

project(rasm-rhino-consumer LANGUAGES C CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(consumer)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [INTERFACE]

test_consumer(rasm-rhino SYMBOLS rhino_ HOST_DEPENDENCIES ${rhino_host_dependencies})

# --- [RUNTIME]

if(rhino_runtime_link_options)
    foreach(extension IN ITEMS c cpp)
        set(target "interface_${extension}")
        set(source "${CMAKE_CURRENT_BINARY_DIR}/interface.${extension}")
        configure_file("interface.c" "${source}" COPYONLY)
        add_executable(${target} "${source}")
        target_link_libraries(${target} PRIVATE rasm-rhino::rasm-rhino)
        target_link_options(${target} PRIVATE ${rhino_runtime_link_options})
        add_test(NAME ${target} COMMAND ${target})
        set_tests_properties(${target} PROPERTIES TIMEOUT 120 ENVIRONMENT_MODIFICATION "DYLD_LIBRARY_PATH=unset:;DYLD_FALLBACK_LIBRARY_PATH=unset:;DYLD_INSERT_LIBRARIES=unset:")
    endforeach()
endif()
