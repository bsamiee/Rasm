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

set(active_triplets "")
foreach(triplet_var IN ITEMS VCPKG_TARGET_TRIPLET VCPKG_HOST_TRIPLET)
    if(DEFINED ${triplet_var} AND NOT "${${triplet_var}}" STREQUAL "")
        list(APPEND active_triplets "${${triplet_var}}")
    endif()
endforeach()
list(REMOVE_DUPLICATES active_triplets)
set(pending_triplets "")
foreach(triplet IN LISTS active_triplets)
    list(APPEND pending_triplets "${triplet}.cmake")
endforeach()
set(seen_triplets "")
while(pending_triplets)
    list(POP_FRONT pending_triplets triplet_name)
    if(triplet_name IN_LIST seen_triplets)
        continue()
    endif()
    list(APPEND seen_triplets "${triplet_name}")
    set(triplet_file "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/triplets/${triplet_name}")
    if(EXISTS "${triplet_file}")
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${triplet_file}")
        file(STRINGS "${triplet_file}" triplet_includes REGEX "include\\(.*\\)")
        foreach(line IN LISTS triplet_includes)
            if(line MATCHES "/([^/\")]+\\.cmake)")
                list(APPEND pending_triplets "${CMAKE_MATCH_1}")
            endif()
        endforeach()
    endif()
endwhile()
if(DEFINED VCPKG_INSTALLED_DIR)
    foreach(triplet IN LISTS active_triplets)
        file(GLOB installed_port_lists LIST_DIRECTORIES false "${VCPKG_INSTALLED_DIR}/vcpkg/info/*_${triplet}.list")
        foreach(port_list IN LISTS installed_port_lists)
            cmake_path(GET port_list FILENAME port_filename)
            string(REGEX REPLACE "_.*$" "" port_name "${port_filename}")
            if(IS_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/ports/${port_name}")
                file(GLOB_RECURSE port_files CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/ports/${port_name}/*")
                set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${port_files})
            endif()
        endforeach()
    endforeach()
endif()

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
    add_subdirectory("${member}")
endforeach()
