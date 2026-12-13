include_guard(GLOBAL)

# --- [TESTS] ----------------------------------------------------------------------------

function(rasm_test_package target)
    cmake_parse_arguments(PARSE_ARGV 1 consumer "" "" "BUILD_OPTIONS")
    if(consumer_UNPARSED_ARGUMENTS OR consumer_KEYWORDS_MISSING_VALUES)
        message(FATAL_ERROR "Use rasm_test_package(target [BUILD_OPTIONS options...])")
    endif()

    get_target_property(headers ${target} HEADER_SET)
    get_target_property(base ${target} HEADER_DIRS)
    get_target_property(binary ${target} BINARY_DIR)
    cmake_path(NORMAL_PATH base)
    set(inventory "")
    foreach(header IN LISTS headers)
        cmake_path(NORMAL_PATH header)
        cmake_path(RELATIVE_PATH header BASE_DIRECTORY "${base}" OUTPUT_VARIABLE relative)
        list(APPEND inventory "${relative}")
    endforeach()
    if(NOT inventory)
        message(FATAL_ERROR "Failed to derive public header inventory for ${target} from base ${base}")
    endif()
    list(SORT inventory)
    list(JOIN inventory "\n" inventory)
    set(expected_headers "${CMAKE_CURRENT_BINARY_DIR}/headers.txt")
    file(CONFIGURE OUTPUT "${expected_headers}" CONTENT "${inventory}\n" @ONLY)

    set(name "${target}-consumer")
    set(root "${CMAKE_CURRENT_BINARY_DIR}/consumer")
    set(stage "${root}/stage")
    set(prefix "${root}/prefix")
    set(build "${root}/build")
    set(remove
        "${CMAKE_COMMAND}"
        -E
        rm
        -rf
        "${root}"
    )
    add_custom_target(${name}-package ALL)
    add_dependencies(${name}-package ${target})

    add_test(NAME ${name}-empty COMMAND ${remove})
    add_test(
        NAME ${name}-install
        COMMAND "${CMAKE_COMMAND}" --install "${binary}" --prefix "${stage}" --config "$<CONFIG>"
    )
    add_test(
        NAME ${name}-relocate
        COMMAND "${CMAKE_COMMAND}" -E rename "${stage}" "${prefix}"
    )
    add_test(
        NAME ${name}
        COMMAND
            "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --build-and-test "${CMAKE_CURRENT_SOURCE_DIR}/consumer" "${build}" --build-generator "${CMAKE_GENERATOR}" --build-options
            "-DCMAKE_TOOLCHAIN_FILE=${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}" "-DCMAKE_BUILD_TYPE=${CMAKE_BUILD_TYPE}" "-DRASM_SANITIZERS=${RASM_SANITIZERS}" "-DCMAKE_C_COMPILER=${CMAKE_C_COMPILER}"
            "-DCMAKE_CXX_COMPILER=${CMAKE_CXX_COMPILER}" "-DCMAKE_OSX_SYSROOT=${CMAKE_OSX_SYSROOT}" "-DCMAKE_OSX_ARCHITECTURES=${CMAKE_OSX_ARCHITECTURES}"
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=${CMAKE_OSX_DEPLOYMENT_TARGET}" "-DCMAKE_PREFIX_PATH=${prefix}" "-Dexpected_headers=${expected_headers}" "-Dexpected_exports=${binary}/${target}.exports"
            ${consumer_BUILD_OPTIONS} --test-command "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --output-on-failure --no-tests=error
    )
    add_test(NAME ${name}-clean COMMAND ${remove})
    set_tests_properties(${name}-empty PROPERTIES FIXTURES_SETUP "${name}-empty")
    set_tests_properties(${name}-install PROPERTIES FIXTURES_REQUIRED "${name}-empty" FIXTURES_SETUP "${name}-installed")
    set_tests_properties(${name}-relocate PROPERTIES FIXTURES_REQUIRED "${name}-installed" FIXTURES_SETUP "${name}-relocated")
    set_tests_properties(${name} PROPERTIES FIXTURES_REQUIRED "${name}-relocated")
    set_tests_properties(${name}-clean PROPERTIES FIXTURES_CLEANUP "${name}-empty;${name}-installed;${name}-relocated")
endfunction()
