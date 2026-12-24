include_guard(GLOBAL)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(target_metallib target)
    cmake_parse_arguments(PARSE_ARGN library "" "" "SOURCES;INCLUDE_TARGETS;OPTIONS")
    if(library_UNPARSED_ARGUMENTS)
        message(FATAL_ERROR "Unexpected arguments to target_metallib(${target}): ${library_UNPARSED_ARGUMENTS}")
    endif()
    if(NOT TARGET ${target})
        message(FATAL_ERROR "target_metallib(${target}) requires an existing consuming target")
    endif()

    # --- [INPUTS]

    set(roots "")
    set(units ${library_SOURCES})
    foreach(provider IN LISTS library_INCLUDE_TARGETS)
        list(APPEND roots "$<TARGET_PROPERTY:${provider},INTERFACE_METAL_INCLUDE_DIRECTORIES>")
        if(NOT library_SOURCES)
            get_property(kernels TARGET ${provider} PROPERTY SOURCE_SET_kernels)
            list(APPEND units ${kernels})
        endif()
    endforeach()
    set(includes "$<REMOVE_DUPLICATES:$<PATH:NORMAL_PATH,${roots}>>")
    if(NOT units)
        message(FATAL_ERROR "target_metallib(${target}) requires Metal source files")
    endif()
    if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
        message(FATAL_ERROR "target_metallib(${target}) requires CMAKE_OSX_DEPLOYMENT_TARGET")
    endif()
    set(metal_config "${CMAKE_SOURCE_DIR}/.config/metal.cfg")

    # --- [COMPILER]

    find_program(xcrun xcrun REQUIRED)
    set(sdk "${CMAKE_OSX_SYSROOT}")
    if(NOT sdk)
        set(sdk macosx)
    endif()
    set(driver "${xcrun}" --sdk "${sdk}")
    get_property(metal_version GLOBAL PROPERTY "metal_version_${sdk}")
    if(NOT metal_version)
        execute_process(COMMAND ${driver} metal --version OUTPUT_VARIABLE compiler OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
        execute_process(COMMAND ${driver} --show-sdk-build-version OUTPUT_VARIABLE build OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
        string(REGEX MATCH "^[^\n]*" compiler "${compiler}")
        set(metal_version "${build}\n${compiler}")
        set_property(GLOBAL PROPERTY "metal_version_${sdk}" "${metal_version}")
    endif()
    set(debug_info "$<NOT:$<CONFIG:Release>>")
    set(target_flags "-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}" "$<${debug_info}:-frecord-sources>")
    set(compile_flags ${library_OPTIONS} "$<${debug_info}:-gline-tables-only>")
    set(metal ${driver} metal ${target_flags})
    set(identity "${metal_version}\n${sdk}\n${target_flags}")
    cmake_path(RELATIVE_PATH metal_config BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" OUTPUT_VARIABLE config_identity)

    # --- [COMPILATION]

    set(metallib ${target}-metallib)
    get_property(runtime TARGET ${target} PROPERTY RUNTIME_OUTPUT_DIRECTORY)
    if(NOT runtime)
        get_target_property(runtime ${target} BINARY_DIR)
    endif()
    if(CMAKE_CONFIGURATION_TYPES AND NOT runtime MATCHES "\\$<")
        string(APPEND runtime "/$<CONFIG>")
    endif()
    cmake_path(ABSOLUTE_PATH runtime BASE_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}" NORMALIZE)
    set(output "${runtime}/${target}.metallib")
    set(intermediates "${CMAKE_CURRENT_BINARY_DIR}/${metallib}-$<CONFIG>")
    set(compile_inputs "${intermediates}.compiler")
    file(GENERATE OUTPUT "${compile_inputs}" CONTENT "${identity}\n${config_identity}\n${compile_flags}\n$<PATH:RELATIVE_PATH,${includes},${CMAKE_SOURCE_DIR}>\n" TARGET ${target})

    set(sources "")
    foreach(source IN LISTS units)
        cmake_path(ABSOLUTE_PATH source NORMALIZE)
        list(APPEND sources "${source}")
    endforeach()
    list(REMOVE_DUPLICATES sources)
    list(SORT sources)

    set(air_files "")
    set(unit_identities "")
    foreach(unit IN LISTS sources)
        cmake_path(RELATIVE_PATH unit BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" OUTPUT_VARIABLE relative)
        cmake_path(IS_PREFIX CMAKE_SOURCE_DIR "${unit}" local)
        if(NOT local)
            string(SHA256 external_hash "${unit}")
            cmake_path(GET unit FILENAME unit_name)
            set(relative "_external/${external_hash}/${unit_name}")
        endif()
        set(air "${intermediates}.air/${relative}.air")
        cmake_path(GET air PARENT_PATH air_dir)
        set(depfile "${air}.d")
        add_custom_command(
            OUTPUT "${air}"
            COMMAND "${CMAKE_COMMAND}" -E make_directory "${air_dir}"
            COMMAND ${metal} --config "${metal_config}" ${compile_flags} "$<LIST:TRANSFORM,${includes},PREPEND,-I>" -MMD -MF "${depfile}" -MQ "${air}" -c "${unit}" -o "${air}"
            DEPENDS "${unit}" "${metal_config}" "${compile_inputs}"
            DEPFILE "${depfile}"
            COMMAND_EXPAND_LISTS
            VERBATIM
        )
        list(APPEND air_files "${air}")
        list(APPEND unit_identities "${relative}")
    endforeach()

    # --- [LINKING]

    set(link_inputs "${intermediates}.link")
    file(GENERATE OUTPUT "${link_inputs}" CONTENT "${identity}\n${unit_identities}\n")
    add_custom_command(
        OUTPUT "${output}"
        COMMAND "${CMAKE_COMMAND}" -E make_directory "${runtime}"
        COMMAND ${metal} ${air_files} -o "${output}"
        DEPENDS ${air_files} "${link_inputs}"
        COMMAND_EXPAND_LISTS
        VERBATIM
    )
    add_custom_target(${metallib} DEPENDS "${output}" SOURCES ${sources} "${metal_config}")

    target_sources(${target} PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${runtime}" FILES "${output}")
    add_dependencies(${target} ${metallib})
endfunction()
