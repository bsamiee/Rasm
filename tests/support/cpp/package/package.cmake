include_guard(DIRECTORY)

# --- [INSTALLATION] ---------------------------------------------------------------------

if(CMAKE_SCRIPT_MODE_FILE)
    file(REMOVE_RECURSE "${root}")

    # --- [HEADER_INVENTORY]

    set(inventory "")
    foreach(set IN LISTS header_sets)
        foreach(header IN LISTS headers_${set})
            cmake_path(ABSOLUTE_PATH header BASE_DIRECTORY "${source}" NORMALIZE)
            set(contained FALSE)
            foreach(base IN LISTS bases_${set})
                cmake_path(ABSOLUTE_PATH base BASE_DIRECTORY "${source}" NORMALIZE)
                cmake_path(IS_PREFIX base "${header}" contained)
                if(contained)
                    cmake_path(RELATIVE_PATH header BASE_DIRECTORY "${base}" OUTPUT_VARIABLE relative)
                    file(SHA256 "${header}" hash)
                    list(APPEND inventory "${set} ${relative} ${hash}")
                    break()
                endif()
            endforeach()
            if(NOT contained)
                message(FATAL_ERROR "${header} sits outside the declared header roots ${bases_${set}}")
            endif()
        endforeach()
    endforeach()
    if(NOT inventory)
        message(FATAL_ERROR "No public files in ${target}'s interface header sets: ${header_sets}")
    endif()
    list(SORT inventory)
    list(JOIN inventory "\n" inventory)
    file(WRITE "${expected_includes}" "${inventory}\n")

    # --- [RELOCATION]

    execute_process(
        COMMAND "${CMAKE_COMMAND}" -E env --unset=DESTDIR --unset=CMAKE_INSTALL_MODE "${CMAKE_COMMAND}" --install "${binary}" --prefix "${stage}" --config "${configuration}"
        COMMAND_ERROR_IS_FATAL ANY
    )
    cmake_path(GET prefix PARENT_PATH destination)
    file(MAKE_DIRECTORY "${destination}")
    file(RENAME "${stage}" "${prefix}")
    return()
endif()

# --- [TESTS] ----------------------------------------------------------------------------

function(test_package target)
    cmake_parse_arguments(PARSE_ARGN consumer "" "CLIENT" "FRAMEWORKS;HOST;RUNTIME")
    if(consumer_UNPARSED_ARGUMENTS OR NOT consumer_CLIENT)
        message(FATAL_ERROR "Use test_package(target CLIENT source [FRAMEWORKS names...] [HOST targets...] [RUNTIME targets...])")
    endif()

    # --- [INPUTS]

    get_property(source TARGET ${target} PROPERTY SOURCE_DIR)
    get_property(binary TARGET ${target} PROPERTY BINARY_DIR)
    get_property(sets TARGET ${target} PROPERTY INTERFACE_HEADER_SETS)

    set(header_inputs "")
    foreach(set IN LISTS sets)
        get_property(headers TARGET ${target} PROPERTY HEADER_SET_${set})
        get_property(bases TARGET ${target} PROPERTY HEADER_DIRS_${set})
        string(APPEND header_inputs "    set(headers_${set} [==[${headers}]==])\n    set(bases_${set} [==[${bases}]==])\n")
    endforeach()

    set(name "${target}-consumer")
    set(root "${CMAKE_CURRENT_BINARY_DIR}/${name}-$<CONFIG>")
    set(prefix "${root}/relocated/package prefix")
    get_directory_property(toolchain DIRECTORY "${binary}" DEFINITION CMAKE_TOOLCHAIN_FILE)
    get_directory_property(vcpkg DIRECTORY "${binary}" DEFINITION VCPKG_TOOLCHAIN)
    if(vcpkg)
        get_directory_property(toolchain DIRECTORY "${binary}" DEFINITION VCPKG_CHAINLOAD_TOOLCHAIN_FILE)
    endif()
    set(expected_includes "${root}/expected.includes")

    # --- [HOST]

    set(host_dependencies "")
    foreach(library IN LISTS consumer_HOST)
        get_property(libraries TARGET ${library} PROPERTY INTERFACE_LINK_LIBRARIES)
        get_property(link_dependencies TARGET ${library} PROPERTY INTERFACE_LINK_DEPENDS)
        set(stubs ${libraries} ${link_dependencies})
        list(FILTER stubs INCLUDE REGEX "[.]tbd$")
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${stubs})
        foreach(stub IN LISTS stubs)
            file(READ "${stub}" interface)
            string(JSON install_names ARRAY_SPLIT "${interface}" main_library install_names)
            foreach(record IN LISTS install_names)
                string(JSON install_name GET "${record}" name)
                list(APPEND host_dependencies "${install_name}")
            endforeach()
        endforeach()
    endforeach()
    list(REMOVE_DUPLICATES host_dependencies)

    set(runtime_options "")
    foreach(library IN LISTS consumer_RUNTIME)
        get_property(options TARGET ${library} PROPERTY INTERFACE_LINK_OPTIONS)
        list(APPEND runtime_options ${options})
    endforeach()

    # --- [CLIENT]

    cmake_path(ABSOLUTE_PATH consumer_CLIENT NORMALIZE OUTPUT_VARIABLE client)
    set(frameworks "${consumer_FRAMEWORKS}")
    set(languages C CXX)
    if(client MATCHES "[.]mm$")
        list(APPEND languages OBJCXX)
    endif()

    # --- [CONFIGURATION]

    get_directory_property(producer_variables DIRECTORY "${binary}" VARIABLES)
    set(settings "")
    foreach(
        variable
        IN
        ITEMS
            TOOLCHAIN_SANITIZERS
            CMAKE_C_COMPILER
            CMAKE_C_COMPILER_ARG1
            CMAKE_C_COMPILER_TARGET
            CMAKE_CXX_COMPILER
            CMAKE_CXX_COMPILER_ARG1
            CMAKE_CXX_COMPILER_TARGET
            CMAKE_OBJCXX_COMPILER
            CMAKE_OBJCXX_COMPILER_ARG1
            CMAKE_OBJCXX_COMPILER_TARGET
            CMAKE_SYSROOT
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
    )
        if(variable IN_LIST producer_variables)
            get_directory_property(value DIRECTORY "${binary}" DEFINITION ${variable})
            string(APPEND settings "set(CACHE{${variable}} VALUE [==[${value}]==])\n")
        endif()
    endforeach()

    # --- [INITIAL_CACHE]

    string(
        CONFIGURE
            [=[
if(CMAKE_SCRIPT_MODE_FILE)
    cmake_minimum_required(VERSION 4.5)
    set(target [==[@target@]==])
    set(configuration [==[$<CONFIG>]==])
    set(root [==[@root@]==])
    set(prefix [==[@prefix@]==])
    set(stage [==[@root@/stage]==])
    set(source [==[@source@]==])
    set(binary [==[@binary@]==])
    set(expected_includes [==[@expected_includes@]==])
    set(header_sets [==[@sets@]==])
@header_inputs@    include([==[@CMAKE_CURRENT_FUNCTION_LIST_FILE@]==])
    return()
endif()
set(CACHE{CMAKE_TOOLCHAIN_FILE} VALUE [==[@toolchain@]==])
set(CACHE{CMAKE_BUILD_TYPE} VALUE [==[$<CONFIG>]==])
set(CACHE{CMAKE_PREFIX_PATH} VALUE [==[@prefix@]==])
set(CACHE{CMAKE_MODULE_PATH} VALUE [==[@CMAKE_CURRENT_FUNCTION_LIST_DIR@]==])
set(CACHE{CMAKE_FIND_USE_CMAKE_ENVIRONMENT_PATH} VALUE OFF)
set(CACHE{CMAKE_FIND_USE_PACKAGE_REGISTRY} VALUE OFF)
set(CACHE{CMAKE_FIND_USE_SYSTEM_PACKAGE_REGISTRY} VALUE OFF)
set(CACHE{expected_includes} VALUE [==[@expected_includes@]==])
set(CACHE{package} VALUE [==[@target@]==])
set(CACHE{languages} VALUE [==[@languages@]==])
set(CACHE{client} VALUE [==[@client@]==])
set(CACHE{frameworks} VALUE [==[@frameworks@]==])
set(CACHE{runtime_options} VALUE [==[@runtime_options@]==])
set(CACHE{host_dependencies} VALUE [==[@host_dependencies@]==])
@settings@]=]
        initial
        @ONLY
    )
    set(initial_cache "${root}.cmake")
    file(GENERATE OUTPUT "${initial_cache}" CONTENT "${initial}" TARGET ${target})
    file(GLOB_RECURSE inputs CONFIGURE_DEPENDS "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/*")
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${client}" ${inputs})

    # --- [REGISTRATION]

    add_test(NAME ${name}-prepare COMMAND "${CMAKE_COMMAND}" -P "${initial_cache}")
    add_test(
        NAME ${name}
        COMMAND
            "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --build-and-test "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/consumer" "${root}/build" --build-generator "${CMAKE_GENERATOR}" --build-makeprogram
            "${CMAKE_MAKE_PROGRAM}" --build-noclean --build-options -C "${initial_cache}" --test-command "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --output-on-failure --no-tests=error
    )
    add_test(
        NAME ${name}-clean
        COMMAND "${CMAKE_COMMAND}" -E rm -rf "${root}"
    )
    set_tests_properties(${name}-prepare PROPERTIES FIXTURES_SETUP "${name}" FIXTURE_REPEAT_MODE AROUND_EACH_REPEAT)
    set_tests_properties(${name} PROPERTIES FIXTURES_REQUIRED "${name}")
    set_tests_properties(${name}-clean PROPERTIES FIXTURES_CLEANUP "${name}")
endfunction()
