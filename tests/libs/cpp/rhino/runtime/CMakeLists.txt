cmake_minimum_required(VERSION 4.5)

if(TARGET rasm-rhino OR CMAKE_CXX_STANDARD LESS 26)
    return()
endif()

project(rasm-rhino-runtime-tests LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(magic_enum CONFIG REQUIRED)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-rhino-runtime INTERFACE)
target_sources(
    rasm-rhino-runtime
    INTERFACE
        FILE_SET HEADERS
            BASE_DIRS "${CMAKE_SOURCE_DIR}/libs/cpp"
            FILES
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/callbacks.hpp"
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/decoding.hpp"
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/handles.hpp"
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/runtime.h"
                "${CMAKE_SOURCE_DIR}/libs/cpp/rhino/runtime/status.hpp"
)
target_link_libraries(rasm-rhino-runtime INTERFACE magic_enum::magic_enum)
