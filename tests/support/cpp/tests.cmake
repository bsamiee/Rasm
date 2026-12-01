# --- [CTEST] ----------------------------------------------------------------------------

# --- [CATCH_TESTS]

function(add_catch_tests name)
    cmake_parse_arguments(PARSE_ARGV 1 catch "" "" "SOURCES;LIBRARIES")
    add_executable(${name} ${catch_SOURCES})
    target_link_libraries(${name} PRIVATE ${catch_LIBRARIES} Catch2::Catch2WithMain)
    cmake_language(CALL catch_discover_tests ${name} PROPERTIES LABELS catch)
endfunction()

# --- [REJECT_TESTS]

function(add_reject_tests name)
    cmake_parse_arguments(PARSE_ARGV 1 reject "" "SOURCE" "LIBRARIES")
    cmake_path(ABSOLUTE_PATH reject_SOURCE OUTPUT_VARIABLE source)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${source}")
    file(STRINGS "${source}" guards REGEX "^#ifdef REJECT_[A-Za-z0-9_]+$")
    add_library(${name} OBJECT "${source}")
    set_target_properties(${name} PROPERTIES EXPORT_COMPILE_COMMANDS ON)
    target_link_libraries(${name} PRIVATE ${reject_LIBRARIES})
    foreach(guard IN LISTS guards)
        string(REPLACE "#ifdef " "" case "${guard}")
        add_test(
            NAME ${name}-${case}
            COMMAND "${CMAKE_COMMAND}" "-DSOURCE=${source}" "-DCASE=${case}" "-DCOMPILE_COMMANDS=${CMAKE_BINARY_DIR}/compile_commands.json" -P "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/reject.cmake"
        )
        set_tests_properties(${name}-${case} PROPERTIES LABELS reject)
    endforeach()
endfunction()

# --- [FUZZ_TESTS]

function(add_fuzz_test name)
    cmake_parse_arguments(PARSE_ARGV 1 fuzz "" "CORPUS;RUNS" "SOURCES;LIBRARIES")
    if("fuzzer-no-link" IN_LIST RASM_SANITIZERS)
        add_executable(${name} ${fuzz_SOURCES})
        target_link_options(${name} PRIVATE -fsanitize=fuzzer)
        add_test(
            NAME ${name}
            COMMAND ${name} -runs=${fuzz_RUNS} -create_missing_dirs=1 "${CMAKE_CURRENT_BINARY_DIR}/${name}-corpus" "${CMAKE_CURRENT_SOURCE_DIR}/${fuzz_CORPUS}"
        )
        set_tests_properties(${name} PROPERTIES LABELS fuzz)
    else()
        add_library(${name} OBJECT ${fuzz_SOURCES})
    endif()
    target_link_libraries(${name} PRIVATE ${fuzz_LIBRARIES})
endfunction()

# --- [CONSUMER_TESTS]

function(add_consumer_test name)
    cmake_parse_arguments(PARSE_ARGV 1 consumer "" "PACKAGE;SOURCE" "")
    set(prefix "${CMAKE_CURRENT_BINARY_DIR}/${name}/prefix")
    add_custom_target(${name}-package ALL)
    add_dependencies(${name}-package ${consumer_PACKAGE})
    add_test(
        NAME ${name}-empty
        COMMAND "${CMAKE_COMMAND}" -E rm -rf "${prefix}"
    )
    add_test(
        NAME ${name}-install
        COMMAND "${CMAKE_COMMAND}" --install "${${consumer_PACKAGE}_BINARY_DIR}" --prefix "${prefix}"
    )
    add_test(
        NAME ${name}
        COMMAND
            "${CMAKE_CTEST_COMMAND}" --build-and-test "${CMAKE_CURRENT_SOURCE_DIR}/${consumer_SOURCE}" "${CMAKE_CURRENT_BINARY_DIR}/${name}/build" --build-generator "${CMAKE_GENERATOR}"
            --build-options "-DCMAKE_TOOLCHAIN_FILE=${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}" "-DCMAKE_BUILD_TYPE=${CMAKE_BUILD_TYPE}" "-DRASM_SANITIZERS=${RASM_SANITIZERS}"
            "-DCMAKE_PREFIX_PATH=${prefix};${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}" --test-command "${CMAKE_CTEST_COMMAND}" --output-on-failure --no-tests=error
    )
    set_tests_properties(${name}-empty PROPERTIES FIXTURES_SETUP ${name}-prefix)
    set_tests_properties(${name}-install PROPERTIES FIXTURES_REQUIRED ${name}-prefix FIXTURES_SETUP ${name})
    set_tests_properties(${name} PROPERTIES FIXTURES_REQUIRED ${name})
endfunction()
