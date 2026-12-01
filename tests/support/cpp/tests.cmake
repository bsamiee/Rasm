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
    set_target_properties(${name} PROPERTIES EXPORT_COMPILE_COMMANDS ON CXX_CLANG_TIDY "")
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
            COMMAND
                ${name} -runs=${fuzz_RUNS} -create_missing_dirs=1 "-artifact_prefix=${CMAKE_SOURCE_DIR}/.artifacts/crashes/${name}-" "${CMAKE_CURRENT_BINARY_DIR}/${name}-corpus"
                "${CMAKE_CURRENT_SOURCE_DIR}/${fuzz_CORPUS}"
        )
        set_tests_properties(${name} PROPERTIES LABELS fuzz)
    else()
        add_library(${name} OBJECT ${fuzz_SOURCES})
    endif()
    target_link_libraries(${name} PRIVATE ${fuzz_LIBRARIES})
endfunction()

# --- [MACH_O_TESTS]

function(add_mach_o_tests name)
    cmake_parse_arguments(PARSE_ARGV 1 mach_o "" "TARGET" "")
    set(binary "$<TARGET_FILE:${mach_o_TARGET}>")
    set(architectures "${CMAKE_OSX_ARCHITECTURES}")
    if(NOT architectures)
        set(architectures "${CMAKE_SYSTEM_PROCESSOR}")
    endif()
    list(JOIN architectures " " architectures)
    string(REPLACE "." "\\." deployment "${CMAKE_OSX_DEPLOYMENT_TARGET}")
    set(standard_library PASS_REGULAR_EXPRESSION)
    if(CMAKE_CXX_STANDARD_LIBRARIES MATCHES "-nostdlib\\+\\+")
        set(standard_library FAIL_REGULAR_EXPRESSION)
    endif()
    add_custom_target(${name}-binary ALL)
    add_dependencies(${name}-binary ${mach_o_TARGET})
    add_test(NAME ${name}-install-name COMMAND otool -D "${binary}")
    add_test(NAME ${name}-load-commands COMMAND otool -l "${binary}")
    add_test(NAME ${name}-architectures COMMAND lipo -archs "${binary}")
    add_test(NAME ${name}-exports COMMAND nm -gUj "${binary}")
    add_test(NAME ${name}-libraries COMMAND otool -L "${binary}")
    add_test(NAME ${name}-standard-library COMMAND otool -L "${binary}")
    add_test(NAME ${name}-signature COMMAND codesign --display --verbose "${binary}")
    set_tests_properties(${name}-install-name PROPERTIES PASS_REGULAR_EXPRESSION "\n@rpath/$<TARGET_SONAME_FILE_NAME:${mach_o_TARGET}>\n")
    set_tests_properties(${name}-load-commands PROPERTIES PASS_REGULAR_EXPRESSION "minos ${deployment}\n" FAIL_REGULAR_EXPRESSION "LC_RPATH")
    set_tests_properties(${name}-architectures PROPERTIES PASS_REGULAR_EXPRESSION "^${architectures} *\n*$")
    set_tests_properties(${name}-exports PROPERTIES PASS_REGULAR_EXPRESSION "^_rasm_[A-Za-z0-9_]+(\n_rasm_[A-Za-z0-9_]+)*\n*$")
    set_tests_properties(${name}-libraries PROPERTIES PASS_REGULAR_EXPRESSION "^[^\n]+:(\n\t(@rpath|/usr/lib|/System/Library)/[^\n]+)+\n*$")
    set_tests_properties(${name}-standard-library PROPERTIES ${standard_library} "\n\t/usr/lib/libc\\+\\+\\.1\\.dylib ")
    set_tests_properties(${name}-signature PROPERTIES PASS_REGULAR_EXPRESSION "Signature=adhoc\n")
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
