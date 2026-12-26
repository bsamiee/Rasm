project(rasm-test-catch2 LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-catch2 INTERFACE)
target_sources(rasm-test-catch2 INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES corpus.hpp deadline.hpp string_makers.hpp tolerance.hpp)
target_link_libraries(rasm-test-catch2 INTERFACE Catch2::Catch2 magic_enum::magic_enum)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CATCH2]

function(catch2_suite target)
    cmake_parse_arguments(PARSE_ARGN test "GPU" "TIMEOUT;SPEC" "")
    if(test_UNPARSED_ARGUMENTS OR test_KEYWORDS_MISSING_VALUES OR (DEFINED test_TIMEOUT AND test_TIMEOUT STREQUAL ""))
        message(FATAL_ERROR "Use catch2_suite(target [GPU] [TIMEOUT seconds] [SPEC tests])")
    endif()
    set(properties "")
    if(DEFINED test_TIMEOUT)
        list(APPEND properties TIMEOUT "${test_TIMEOUT}")
    endif()
    set(environment BAZEL_TEST=1)
    if(test_GPU)
        list(APPEND properties RESOURCE_LOCK gpu)
    endif()
    if(test_GPU AND NOT test_SPEC STREQUAL "[native]")
        list(APPEND environment MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 MTL_SHADER_VALIDATION_REPORT_TO_STDERR=1 MTL_SHADER_VALIDATION_ABORT_ON_FAULT=1)
    endif()
    string(JOIN [=[\\\\$<SEMICOLON>]=] environment ${environment})
    target_link_libraries(${target} PRIVATE rasm-test-catch2 Catch2::Catch2WithMain)
    catch_discover_tests(
        ${target}
        TEST_SPEC ${test_SPEC}
        DISCOVERY_MODE PRE_TEST
        WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
        TEST_PREFIX "${target}::"
        EXTRA_ARGS --warn=NoAssertions
        ADD_TAGS_AS_LABELS
        SKIP_IS_FAILURE
        PROPERTIES ENVIRONMENT "${environment}" ${properties}
    )
endfunction()

# --- [FUZZING]

function(fuzz_suite target)
    cmake_parse_arguments(PARSE_ARGN fuzz "" "SEEDS" "LIBRARIES;OPTIONS")
    if(fuzz_UNPARSED_ARGUMENTS OR fuzz_KEYWORDS_MISSING_VALUES OR NOT fuzz_SEEDS OR NOT fuzz_LIBRARIES)
        message(FATAL_ERROR "Use fuzz_suite(target SEEDS directory LIBRARIES targets... [OPTIONS flags...])")
    endif()
    if(NOT "fuzzer-no-link" IN_LIST TOOLCHAIN_SANITIZERS)
        return()
    endif()
    cmake_path(ABSOLUTE_PATH fuzz_SEEDS NORMALIZE OUTPUT_VARIABLE corpus)
    file(GLOB seeds CONFIGURE_DEPENDS LIST_DIRECTORIES false "${corpus}/*")
    if(NOT seeds)
        message(FATAL_ERROR "${target} has no seed files in '${corpus}'")
    endif()
    add_executable(${target})
    target_link_libraries(${target} PRIVATE ${fuzz_LIBRARIES})
    target_link_options(${target} PRIVATE -fsanitize=fuzzer "$<$<PLATFORM_ID:Darwin>:LINKER:-no_warn_duplicate_libraries>")
    if(CMAKE_OBJCXX_COMPILER_LOADED)
        set_target_properties(${target} PROPERTIES LINKER_LANGUAGE OBJCXX)
    endif()
    foreach(seed IN LISTS seeds)
        cmake_path(GET seed FILENAME input)
        set(case "${target}::${input}")
        add_test(
            NAME "${case}"
            COMMAND ${target} ${fuzz_OPTIONS} -runs=1 -max_len=0 "${seed}"
        )
        set_tests_properties("${case}" PROPERTIES FIXTURES_SETUP "${target}::seeds" REQUIRED_FILES "${seed}")
    endforeach()
    add_test(
        NAME "${target}"
        COMMAND
            ${target} -runs=100000 -max_total_time=60 -seed=1 ${fuzz_OPTIONS} -create_missing_dirs=1 "-artifact_prefix=${CMAKE_SOURCE_DIR}/.artifacts/crashes/${target}-"
            "${CMAKE_CURRENT_BINARY_DIR}/$<CONFIG>/${target}_corpus" "${corpus}"
    )
    set_tests_properties("${target}" PROPERTIES FIXTURES_REQUIRED "${target}::seeds")
endfunction()
