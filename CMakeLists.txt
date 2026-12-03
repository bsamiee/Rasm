cmake_minimum_required(VERSION 4.5)

# --- [PROJECT] --------------------------------------------------------------------------

project(rasm LANGUAGES CXX)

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

list(APPEND CMAKE_PREFIX_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
set(CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/package.cmake")

# --- [OVERLAYS] -------------------------------------------------------------------------

file(GLOB_RECURSE overlays CONFIGURE_DEPENDS ".config/cmake/ports/*" ".config/cmake/triplets/*")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${overlays})

# --- [TESTING] --------------------------------------------------------------------------

enable_testing()

# --- [MEMBERS] --------------------------------------------------------------------------

file(
    GLOB members
    CONFIGURE_DEPENDS
    RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}"
    "libs/cpp/*/CMakeLists.txt"
    "libs/cpp/*/*/CMakeLists.txt"
    "tests/libs/cpp/*/CMakeLists.txt"
    "tests/libs/cpp/*/*/CMakeLists.txt"
)
list(TRANSFORM members REPLACE "/CMakeLists.txt$" "")
foreach(member IN LISTS members)
    cmake_path(GET member PARENT_PATH parent)
    if(NOT parent IN_LIST members)
        add_subdirectory("${member}")
    endif()
endforeach()
