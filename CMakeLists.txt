cmake_minimum_required(VERSION 4.5)

# --- [PROJECT] --------------------------------------------------------------------------

project(rasm SPDX_LICENSE MIT HOMEPAGE_URL "https://github.com/bsamiee/Rasm" LANGUAGES CXX)

# --- [POLICY] ---------------------------------------------------------------------------

set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_LINK_WARNING_AS_ERROR ON)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

# --- [SEARCH_PATHS] ---------------------------------------------------------------------

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
set(CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/package.cmake")

# --- [OVERLAYS] -------------------------------------------------------------------------

file(READ "${CMAKE_CURRENT_SOURCE_DIR}/vcpkg.json" manifest)
foreach(kind IN ITEMS overlay-triplets overlay-ports)
    string(JSON roots ARRAY_SPLIT "${manifest}" configuration ${kind})
    foreach(root IN LISTS roots)
        string(JSON root GET "${root}")
        file(GLOB_RECURSE overlays CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/${root}/*")
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${overlays})
    endforeach()
endforeach()

# --- [TESTS] ----------------------------------------------------------------------------

enable_testing()

# --- [MEMBERS] --------------------------------------------------------------------------

set(discovered "")
foreach(
    layer
    IN
    ITEMS
        "libs/cpp/data/*"
        "libs/cpp/graphics/shading"
        "libs/cpp/graphics/*"
        "libs/cpp/rhino/core"
        "libs/cpp/rhino/modeling"
        "libs/cpp/rhino/document"
        "libs/cpp/rhino/events"
        "libs/cpp/rhino/viewport"
        "libs/cpp/rhino/interactive"
        "libs/cpp/rhino/render"
        "libs/cpp/rhino/session"
        "libs/cpp/*"
        "libs/cpp/*/*"
        "tests/support/cpp/catch2"
        "tests/support/cpp/*"
        "tests/libs/cpp/*/*"
        "tests/benchmarks/cpp/*/*"
)
    file(GLOB members CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "${layer}/CMakeLists.txt")
    list(TRANSFORM members REPLACE "/CMakeLists.txt$" "")
    foreach(member IN LISTS members)
        if(NOT member IN_LIST discovered)
            add_subdirectory("${member}")
            list(APPEND discovered "${member}")
        endif()
    endforeach()
endforeach()
