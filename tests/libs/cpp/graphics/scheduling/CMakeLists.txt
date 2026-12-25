project(rasm-scheduling-tests LANGUAGES CXX OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")

# --- [TESTS] ----------------------------------------------------------------------------

add_executable(rasm-scheduling-tests schedule_test.mm)
target_link_libraries(rasm-scheduling-tests PRIVATE rasm-scheduling rasm-test-metal)
target_include_directories(rasm-scheduling-tests PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
catch2_suite(rasm-scheduling-tests TIMEOUT 30)

# --- [LAYOUTS]

set(digest "${CMAKE_SOURCE_DIR}/.config/cmake/digest.cmake")
foreach(layout IN ITEMS current moved)
    set(headers "${CMAKE_CURRENT_SOURCE_DIR}/layouts/${layout}")
    set(folder "${CMAKE_CURRENT_BINARY_DIR}/layouts/${layout}")
    add_custom_command(
        OUTPUT "${folder}/layout.metal" "${folder}/digest.h"
        COMMAND
            "${CMAKE_COMMAND}" "-Dinterface_root=${headers}" "-Dinterface_headers=${headers}/noise.h" "-Dinterface_output=${folder}/layout.metal;${folder}/digest.h"
            "-Dinterface_content=[[visible]] void layout_@digest@() {};#pragma once\\n\\nconstexpr unsigned long long ${layout}_digest = 0x@digest@\\;" -P "${digest}"
        DEPENDS "${headers}/noise.h" "${digest}"
        VERBATIM
    )
    configure_file(layouts/noise.metal "${folder}/noise.metal" COPYONLY)
    add_library(${PROJECT_NAME}-${layout} INTERFACE)
    target_include_directories(${PROJECT_NAME}-${layout} INTERFACE "${headers}")
    target_metallib(${PROJECT_NAME}-${layout} SOURCES "${folder}/noise.metal" "${folder}/layout.metal" INCLUDE_TARGETS ${PROJECT_NAME}-${layout})
    target_sources(rasm-scheduling-tests PRIVATE "${folder}/digest.h")
endforeach()
