project(rasm-scheduling-tests LANGUAGES CXX OBJCXX)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [CASES]

add_metal_executable(${PROJECT_NAME} SOURCES "*_test.mm" LIBRARIES rasm-scheduling rasm-test-metal)
target_include_directories(${PROJECT_NAME} PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
discover_cases(${PROJECT_NAME})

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
    configure_file(layouts/noise.metal.in "${folder}/noise.metal" COPYONLY)
    add_library(${PROJECT_NAME}-${layout} INTERFACE)
    target_sources(${PROJECT_NAME}-${layout} INTERFACE FILE_SET HEADERS BASE_DIRS "${headers}" FILES "${headers}/noise.h")
    target_metallib(${PROJECT_NAME}-${layout} SOURCES "${folder}/noise.metal" "${folder}/layout.metal" INCLUDE_TARGETS ${PROJECT_NAME}-${layout})
endforeach()
