if(NOT catch2 IN_LIST VCPKG_MANIFEST_FEATURES OR NOT magic-enum IN_LIST VCPKG_MANIFEST_FEATURES)
    return()
endif()

project(rasm-test-catch2 LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-catch2 INTERFACE)
target_sources(rasm-test-catch2 INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES string_makers.hpp matchers.hpp)
target_link_libraries(rasm-test-catch2 INTERFACE Catch2::Catch2 magic_enum::magic_enum)

add_library(rasm-test-catch2-main STATIC main.cpp)
target_link_libraries(rasm-test-catch2-main PUBLIC rasm-test-catch2)

# --- [DISCOVERY] ------------------------------------------------------------------------

function(rasm_test target)
    cmake_parse_arguments(PARSE_ARGV 1 test "" "TIMEOUT;LOCK" "")
    if(test_UNPARSED_ARGUMENTS OR test_KEYWORDS_MISSING_VALUES)
        message(FATAL_ERROR "Use rasm_test(target [TIMEOUT seconds] [LOCK name])")
    endif()
    set(properties "")
    if(DEFINED test_TIMEOUT)
        list(APPEND properties TIMEOUT "${test_TIMEOUT}")
    endif()
    if(DEFINED test_LOCK)
        list(APPEND properties RESOURCE_LOCK "${test_LOCK}")
    endif()
    catch_discover_tests(${target} DISCOVERY_MODE PRE_TEST TEST_PREFIX "${target}::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES ${properties})
endfunction()
