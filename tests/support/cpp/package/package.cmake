include_guard(GLOBAL)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(test_package target)
    cmake_parse_arguments(PARSE_ARGN client "" "" "CLIENT;FRAMEWORKS;NEEDED;RUNTIME")

    # --- [BUILD_TREES]

    set(pending ${target})
    set(visited "")
    set(trees "")
    while(pending)
        list(POP_FRONT pending package)
        if(package IN_LIST visited OR NOT TARGET "${package}")
            continue()
        endif()
        list(APPEND visited ${package})
        get_target_property(imported ${package} IMPORTED)
        if(imported)
            continue()
        endif()
        get_target_property(tree ${package} BINARY_DIR)
        get_directory_property(dependencies DIRECTORY "${tree}" DEFINITION package_dependencies)
        get_property(linked TARGET ${package} PROPERTY INTERFACE_LINK_LIBRARIES)
        list(APPEND trees "${tree}")
        list(APPEND pending ${dependencies} ${linked})
    endwhile()
    list(REMOVE_DUPLICATES trees)

    # --- [PACKAGE_NAME]

    set(package ${target})
    get_target_property(type ${target} TYPE)
    if(NOT type STREQUAL SHARED_LIBRARY)
        get_target_property(tree ${target} BINARY_DIR)
        get_directory_property(package DIRECTORY "${tree}" DEFINITION PROJECT_NAME)
    endif()

    # --- [CLIENT]

    set(client ${client_CLIENT})
    list(TRANSFORM client PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/")
    if(CMAKE_CXX_CLANG_TIDY AND client MATCHES "[.](c|cpp|m|mm)(;|$)")
        add_library(${target}-client OBJECT EXCLUDE_FROM_ALL ${client})
        target_link_libraries(${target}-client PRIVATE ${target})
    endif()
    list(TRANSFORM client_FRAMEWORKS REPLACE "^(.+)$" "$<LINK_LIBRARY:FRAMEWORK,\\1>" OUTPUT_VARIABLE client_libraries)
    list(TRANSFORM client_NEEDED REPLACE "^(.+)$" "$<LINK_LIBRARY:NEEDED_FRAMEWORK,\\1>" OUTPUT_VARIABLE needed)
    list(APPEND client_libraries ${needed})
    set(client_options "")
    foreach(library IN LISTS client_RUNTIME)
        get_property(options TARGET ${library} PROPERTY INTERFACE_LINK_OPTIONS)
        list(APPEND client_options ${options})
    endforeach()

    # --- [CONFIGURATION]

    set(folder "${CMAKE_CURRENT_BINARY_DIR}/${target}-package")
    set(imported "${package}::${target}")
    set(CMAKE_TOOLCHAIN_FILE "${VCPKG_CHAINLOAD_TOOLCHAIN_FILE}")
    set(CMAKE_PREFIX_PATH "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}")
    set(dialects "${CMAKE_SOURCE_DIR}/.config/cmake/dialects.cmake")
    set(settings "")
    foreach(
        variable
        IN
        ITEMS
            CMAKE_BUILD_TYPE
            CMAKE_CXX_COMPILER
            CMAKE_CXX_STANDARD
            CMAKE_C_COMPILER
            CMAKE_C_STANDARD
            CMAKE_OSX_ARCHITECTURES
            CMAKE_OSX_DEPLOYMENT_TARGET
            CMAKE_OSX_SYSROOT
            CMAKE_PREFIX_PATH
            CMAKE_TOOLCHAIN_FILE
            TOOLCHAIN_SANITIZERS
            client
            client_libraries
            client_options
            dialects
            imported
            package
            trees
    )
        if(DEFINED ${variable})
            string(APPEND settings "set(CACHE{${variable}} FORCE VALUE [==[${${variable}}]==])\n")
        endif()
    endforeach()
    file(CONFIGURE OUTPUT "${folder}.cmake" CONTENT "${settings}" @ONLY)

    # --- [REGISTRATION]

    add_test(
        NAME ${target}-package
        COMMAND
            "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --build-and-test "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/consumer" "${folder}" --build-generator "${CMAKE_GENERATOR}" --build-makeprogram
            "${CMAKE_MAKE_PROGRAM}" --build-noclean --build-options -C "${folder}.cmake" --test-command "${CMAKE_CTEST_COMMAND}" -C "$<CONFIG>" --output-on-failure --no-tests=ignore
    )
endfunction()
