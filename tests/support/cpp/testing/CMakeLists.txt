project(rasm-test-catch2 LANGUAGES CXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(Catch2 3 CONFIG REQUIRED GLOBAL)
find_package(compiler-rt REQUIRED GLOBAL COMPONENTS fuzzer)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
include(Catch)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-test-catch2 INTERFACE)
target_sources(rasm-test-catch2 INTERFACE FILE_SET HEADERS BASE_DIRS .. FILES corpus.hxx string_makers.hxx tolerance.hxx)
target_link_libraries(rasm-test-catch2 INTERFACE Catch2::Catch2 compiler-rt::fuzzer magic_enum::magic_enum)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CATCH2]

function(discover_cases target)
    cmake_parse_arguments(PARSE_ARGN cases "" "SPEC" "")
    target_link_libraries(${target} PRIVATE rasm-test-catch2 Catch2::Catch2WithMain)
    if(CMAKE_CXX_CLANG_TIDY)
        return()
    endif()
    catch_discover_tests(
        ${target}
        TEST_SPEC ${cases_SPEC}
        DISCOVERY_MODE PRE_TEST
        WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
        TEST_PREFIX "${target}::"
        EXTRA_ARGS --warn=NoAssertions
        ADD_TAGS_AS_LABELS
        SKIP_IS_FAILURE
        PROPERTIES TIMEOUT 60 ${cases_UNPARSED_ARGUMENTS}
    )
endfunction()

function(add_suite target)
    add_folder_executable(${target} ${ARGN})
    discover_cases(${target})
    file(GLOB_RECURSE fuzzers CONFIGURE_DEPENDS "*_fuzzer.cpp")
    foreach(fuzzer IN LISTS fuzzers)
        cmake_path(GET fuzzer STEM name)
        fuzz_suite(${target}-${name} "${fuzzer}" ${ARGN})
    endforeach()
endfunction()

# --- [FUZZING]

function(fuzz_suite target source)
    cmake_parse_arguments(PARSE_ARGN fuzz "" "" "LIBRARIES;OPTIONS")
    cmake_path(ABSOLUTE_PATH source NORMALIZE)
    cmake_path(GET source STEM entry)
    set_property(SOURCE "${source}" APPEND PROPERTY COMPILE_DEFINITIONS "$<$<NOT:$<STREQUAL:$<TARGET_PROPERTY:NAME>,${target}>>:LLVMFuzzerTestOneInput=${entry}>")
    if(NOT "fuzzer-no-link" IN_LIST TOOLCHAIN_SANITIZERS)
        return()
    endif()
    cmake_path(REPLACE_EXTENSION source LAST_ONLY "" OUTPUT_VARIABLE corpus)
    string(APPEND corpus _seed_corpus)
    file(GLOB seeds CONFIGURE_DEPENDS LIST_DIRECTORIES false "${corpus}/*")
    if(NOT seeds)
        message(FATAL_ERROR "${source} starts from the inputs in '${corpus}', which holds none")
    endif()
    add_executable(${target} "${source}")
    target_link_libraries(${target} PRIVATE compiler-rt::fuzzer magic_enum::magic_enum ${fuzz_LIBRARIES})
    target_link_options(${target} PRIVATE -fsanitize=fuzzer "$<$<PLATFORM_ID:Darwin>:LINKER:-no_warn_duplicate_libraries>")
    if(source MATCHES "[.]mm$")
        set_property(TARGET ${target} PROPERTY LINKER_LANGUAGE OBJCXX)
    endif()
    set(options -rss_limit_mb=0 -malloc_limit_mb=2048 ${fuzz_OPTIONS})
    foreach(seed IN LISTS seeds)
        cmake_path(GET seed FILENAME input)
        set(case "${target}::${input}")
        add_test(
            NAME "${case}"
            COMMAND ${target} ${options} -runs=1 -max_len=0 "${seed}"
        )
        set_tests_properties("${case}" PROPERTIES FIXTURES_SETUP "${target}::seeds" REQUIRED_FILES "${seed}")
    endforeach()
    add_test(
        NAME "${target}"
        COMMAND
            ${target} -runs=100000 -max_total_time=60 -seed=1 ${options} -create_missing_dirs=1 "-artifact_prefix=${CMAKE_SOURCE_DIR}/.artifacts/crashes/${target}-"
            "${CMAKE_CURRENT_BINARY_DIR}/$<CONFIG>/${target}_corpus" "${corpus}"
    )
    set_tests_properties("${target}" PROPERTIES FIXTURES_REQUIRED "${target}::seeds")
endfunction()
