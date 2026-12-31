project(rasm-scheduling-queues-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(metallib)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CASES]

add_metal_suite(${PROJECT_NAME} LIBRARIES rasm-scheduling)
target_include_directories(${PROJECT_NAME} PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")

# --- [LAYOUTS]

set(digest "${CMAKE_SOURCE_DIR}/.config/cmake/digest.cmake")
foreach(layout IN ITEMS current moved)
    set(headers "${CMAKE_CURRENT_SOURCE_DIR}/layouts/${layout}")
    set(folder "${CMAKE_CURRENT_BINARY_DIR}/layouts/${layout}")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${headers}/noise.h" "${digest}")
    execute_process(
        COMMAND
            "${CMAKE_COMMAND}" "-Dinterface_root=${headers}" "-Dinterface_headers=${headers}/noise.h" "-Dinterface_output=${folder}/layout.metal;${folder}/digest.h"
            "-Dinterface_content=[[visible]] void layout_@digest@() {};#pragma once\\n\\nconstexpr unsigned long long ${layout}_digest = 0x@digest@\\;" -P "${digest}"
        COMMAND_ERROR_IS_FATAL ANY
    )
    add_library(${PROJECT_NAME}-${layout} INTERFACE)
    target_metallib(${PROJECT_NAME}-${layout} SOURCES "${folder}/layout.metal")
    target_link_libraries(${PROJECT_NAME} PRIVATE ${PROJECT_NAME}-${layout})
endforeach()

# --- [PACKAGES]

test_package(rasm-graphics CLIENT client.c client_host.m client_host.h FRAMEWORKS Foundation Metal NEEDED CoreGraphics)
test_package(rasm-scheduling)
