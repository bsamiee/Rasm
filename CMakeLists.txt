cmake_minimum_required(VERSION 4.5)

project(rasm LANGUAGES CXX)

# --- [POLICY] ---------------------------------------------------------------------------

set(CMAKE_COMPILE_WARNING_AS_ERROR ON)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_LINK_LIBRARIES_ONLY_TARGETS ON)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

# --- [PACKAGING] ------------------------------------------------------------------------

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake")
set(CMAKE_PROJECT_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/.config/cmake/package.cmake")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ".config/cmake/triplets/${VCPKG_TARGET_TRIPLET}.cmake" ".config/cmake/triplets/${VCPKG_HOST_TRIPLET}.cmake")

# --- [MEMBERS] --------------------------------------------------------------------------

option(BUILD_TESTING "Whether the test project of each package builds" ON)
file(GLOB manifests CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "libs/cpp/*/CMakeLists.txt" "libs/cpp/*/*/CMakeLists.txt")
if(BUILD_TESTING)
    enable_testing()
    set(CMAKE_CATCH_DISCOVER_TESTS_DISCOVERY_MODE PRE_TEST)
    include(.config/cmake/tests.cmake)
    file(GLOB suites CONFIGURE_DEPENDS RELATIVE "${CMAKE_CURRENT_SOURCE_DIR}" "tests/libs/cpp/*/CMakeLists.txt" "tests/libs/cpp/*/*/CMakeLists.txt")
endif()
foreach(manifest IN LISTS manifests suites)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${manifest}")
    file(READ "${manifest}" listed)
    string(REGEX REPLACE "#[^\n]*" "" listed "${listed}")
    string(REGEX MATCHALL "find_package\\([^)]*\\)" calls "${listed}")
    set(served TRUE)
    foreach(call IN LISTS calls)
        if(call MATCHES "[ \t\r\n]REQUIRED[ \t\r\n)]")
            string(REGEX MATCH "^find_package\\([ \t\r\n]*([A-Za-z0-9_]+)" named "${call}")
            if(CMAKE_DISABLE_FIND_PACKAGE_${CMAKE_MATCH_1})
                set(served FALSE)
            endif()
        endif()
    endforeach()
    if(served)
        cmake_path(GET manifest PARENT_PATH member)
        add_subdirectory("${member}")
    endif()
endforeach()
