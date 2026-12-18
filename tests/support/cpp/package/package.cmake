include_guard(GLOBAL)

# --- [TESTS] ----------------------------------------------------------------------------

function(test_package target)
    cmake_parse_arguments(PARSE_ARGV 1 consumer "" "" "BUILD_OPTIONS")
    if(consumer_UNPARSED_ARGUMENTS OR consumer_KEYWORDS_MISSING_VALUES)
        message(FATAL_ERROR "Use test_package(target [BUILD_OPTIONS options...])")
    endif()

    get_target_property(sets ${target} INTERFACE_HEADER_SETS)
    get_target_property(binary ${target} BINARY_DIR)
    set(inventory "")
    foreach(set IN LISTS sets)
        get_target_property(headers ${target} HEADER_SET_${set})
        get_target_property(base ${target} HEADER_DIRS_${set})
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${headers})
        foreach(header IN LISTS headers)
            foreach(root IN LISTS base)
                cmake_path(IS_PREFIX root "${header}" NORMALIZE contained)
                if(contained)
                    file(RELATIVE_PATH relative "${root}" "${header}")
                    file(SHA256 "${header}" hash)
                    list(APPEND inventory "${set} ${relative} ${hash}")
                    break()
                endif()
            endforeach()
            if(NOT contained)
                message(FATAL_ERROR "${header} sits outside the declared header roots ${base}")
            endif()
        endforeach()
    endforeach()
    if(NOT inventory)
        message(FATAL_ERROR "Failed to derive the public include inventory of ${target} from its interface header sets ${sets}")
    endif()
    list(SORT inventory)
    list(JOIN inventory "\n" inventory)
    set(expected_includes "${CMAKE_CURRENT_BINARY_DIR}/${target}.includes")
    file(CONFIGURE OUTPUT "${expected_includes}" CONTENT "${inventory}\n" @ONLY)

    set(name "${target}-consumer")
    set(root "${CMAKE_CURRENT_BINARY_DIR}/${name}")
    set(stage "${root}/stage")
    set(CMAKE_PREFIX_PATH "${root}/prefix")
    set(CMAKE_MODULE_PATH "${CMAKE_CURRENT_FUNCTION_LIST_DIR}")
    set(CMAKE_TOOLCHAIN_FILE "${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}")
    set(expected_exports "${binary}/${target}.exports")
    set(settings "")
    foreach(
        variable
        IN
        ITEMS
            CMAKE_TOOLCHAIN_FILE
            CMAKE_BUILD_TYPE
            TOOLCHAIN_SANITIZERS
            CMAKE_C_COMPILER
            CMAKE_CXX_COMPILER
            CMAKE_OSX_SYSROOT
            CMAKE_OSX_ARCHITECTURES
            CMAKE_OSX_DEPLOYMENT_TARGET
            CMAKE_C_STANDARD
            CMAKE_C_STANDARD_REQUIRED
            CMAKE_C_EXTENSIONS
            CMAKE_CXX_STANDARD
            CMAKE_CXX_STANDARD_REQUIRED
            CMAKE_CXX_EXTENSIONS
            CMAKE_COMPILE_WARNING_AS_ERROR
            CMAKE_LINK_WARNING_AS_ERROR
            CMAKE_PREFIX_PATH
            CMAKE_MODULE_PATH
            expected_includes
            expected_exports
    )
        string(APPEND settings "set(${variable} [==[${${variable}}]==] CACHE STRING \"\")\n")
    endforeach()
    set(initial_cache "${root}.cmake")
    file(CONFIGURE OUTPUT "${initial_cache}" CONTENT "${settings}" @ONLY)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/consumer.cmake" "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/exports.cmake")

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
        COMMAND "${CMAKE_COMMAND}" -E rename "${stage}" "${CMAKE_PREFIX_PATH}"
    )
    add_test(
        NAME ${name}
        COMMAND
            "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --build-and-test "${CMAKE_CURRENT_SOURCE_DIR}/consumer" "${root}/build" --build-generator "${CMAKE_GENERATOR}" --build-options "-C${initial_cache}"
            ${consumer_BUILD_OPTIONS} --test-command "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --output-on-failure --no-tests=error
    )
    add_test(NAME ${name}-clean COMMAND ${remove})
    set_tests_properties(${name}-empty PROPERTIES FIXTURES_SETUP "${name}-empty")
    set_tests_properties(${name}-install PROPERTIES FIXTURES_REQUIRED "${name}-empty" FIXTURES_SETUP "${name}-installed")
    set_tests_properties(${name}-relocate PROPERTIES FIXTURES_REQUIRED "${name}-installed" FIXTURES_SETUP "${name}-relocated")
    set_tests_properties(${name} PROPERTIES FIXTURES_REQUIRED "${name}-relocated")
    set_tests_properties(${name}-clean PROPERTIES FIXTURES_CLEANUP "${name}-empty;${name}-installed;${name}-relocated")
endfunction()
