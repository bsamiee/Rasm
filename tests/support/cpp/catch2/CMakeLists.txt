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
target_sources(rasm-test-catch2 INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES corpus.hpp string_makers.hpp matchers.hpp)
target_link_libraries(rasm-test-catch2 INTERFACE Catch2::Catch2 magic_enum::magic_enum)

add_library(rasm-test-catch2-main STATIC main.cpp)
target_link_libraries(rasm-test-catch2-main PUBLIC rasm-test-catch2)

# --- [DISCOVERY] ------------------------------------------------------------------------

function(rasm_test target)
    cmake_parse_arguments(PARSE_ARGV 1 test "GPU" "TIMEOUT" "")
    if(test_UNPARSED_ARGUMENTS OR test_KEYWORDS_MISSING_VALUES)
        message(FATAL_ERROR "Use rasm_test(target [GPU] [TIMEOUT seconds])")
    endif()
    set(properties "")
    if(DEFINED test_TIMEOUT)
        list(APPEND properties TIMEOUT "${test_TIMEOUT}")
    endif()
    catch_discover_tests(${target} DISCOVERY_MODE PRE_TEST TEST_PREFIX "${target}::" ADD_TAGS_AS_LABELS SKIP_IS_FAILURE PROPERTIES ${properties})
    if(test_GPU)
        set(validation "${CMAKE_CURRENT_BINARY_DIR}/${target}-metal-validation.cmake")
        file(
            CONFIGURE
            OUTPUT "${validation}"
            CONTENT
                [[
if(@target@_TESTS)
    set_tests_properties(
        ${@target@_TESTS}
        PROPERTIES
            RESOURCE_LOCK rasm_gpu
            ENVIRONMENT "MTL_DEBUG_LAYER=1;MTL_SHADER_VALIDATION=1;MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1;MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1"
    )
endif()
]]
            @ONLY
        )
        set_property(DIRECTORY APPEND PROPERTY TEST_INCLUDE_FILES "${validation}")
    endif()
endfunction()
