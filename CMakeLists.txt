cmake_minimum_required(VERSION 4.5)

# --- [FEATURES] -------------------------------------------------------------------------

block(SCOPE_FOR VARIABLES PROPAGATE VCPKG_MANIFEST_FEATURES)
    file(READ "${CMAKE_CURRENT_SOURCE_DIR}/vcpkg.json" catalog)
    file(GLOB_RECURSE lists CONFIGURE_DEPENDS "libs/cpp/CMakeLists.txt" "tests/libs/cpp/CMakeLists.txt")
    foreach(list IN LISTS lists)
        file(READ "${list}" calls)
        string(REGEX MATCHALL "find_package\\([^)]+\\)" calls "${calls}")
        set(named "")
        foreach(call IN LISTS calls)
            string(REGEX MATCHALL "[^ \t\r\n()]+" words "${call}")
            list(GET words 1 package)
            string(TOLOWER "${package}" feature)
            string(JSON row ERROR_VARIABLE absent GET "${catalog}" features "${feature}")
            if(CMAKE_DISABLE_FIND_PACKAGE_${package} AND "REQUIRED" IN_LIST words)
                set(named "")
                break()
            elseif(NOT absent AND NOT CMAKE_DISABLE_FIND_PACKAGE_${package})
                list(APPEND named "${feature}")
            endif()
        endforeach()
        list(APPEND VCPKG_MANIFEST_FEATURES ${named})
    endforeach()
    list(REMOVE_DUPLICATES VCPKG_MANIFEST_FEATURES)
endblock()

# --- [PROJECT] --------------------------------------------------------------------------

project(rasm LANGUAGES CXX)

# --- [POLICY] ---------------------------------------------------------------------------

set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

# --- [SEARCH_PATHS] ---------------------------------------------------------------------

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake" "${CMAKE_CURRENT_SOURCE_DIR}/tests/support/cpp")
list(APPEND CMAKE_PREFIX_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
set(CMAKE_PROJECT_INCLUDE package)

# --- [TRIPLETS] -------------------------------------------------------------------------

set_property(
    DIRECTORY
    APPEND
    PROPERTY CMAKE_CONFIGURE_DEPENDS ".config/cmake/triplets/llvm.cmake" ".config/cmake/triplets/${VCPKG_TARGET_TRIPLET}.cmake" ".config/cmake/triplets/${VCPKG_HOST_TRIPLET}.cmake"
)

# --- [PORTS] ----------------------------------------------------------------------------

file(GLOB_RECURSE ports CONFIGURE_DEPENDS ".config/cmake/ports/*")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${ports})

# --- [TESTING] --------------------------------------------------------------------------

enable_testing()
set(CMAKE_CATCH_DISCOVER_TESTS_DISCOVERY_MODE PRE_TEST)
include(tests)

# --- [MEMBERS] --------------------------------------------------------------------------

file(GLOB manifests CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "libs/cpp/*/CMakeLists.txt" "libs/cpp/*/*/CMakeLists.txt")
file(GLOB suites CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "tests/libs/cpp/*/CMakeLists.txt" "tests/libs/cpp/*/*/CMakeLists.txt")
list(TRANSFORM manifests REPLACE "/CMakeLists.txt$" "" OUTPUT_VARIABLE members)
list(TRANSFORM suites REPLACE "/CMakeLists.txt$" "" OUTPUT_VARIABLE checks)
list(APPEND members ${checks})
foreach(member IN LISTS members)
    set(outermost TRUE)
    foreach(outer IN LISTS members)
        cmake_path(IS_PREFIX outer "${member}" NORMALIZE nested)
        if(nested AND NOT outer STREQUAL member)
            set(outermost FALSE)
        endif()
    endforeach()
    if(outermost)
        add_subdirectory("${member}")
    endif()
endforeach()
