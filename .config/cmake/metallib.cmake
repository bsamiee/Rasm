include_guard(GLOBAL)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(target_metallib target)
    cmake_parse_arguments(PARSE_ARGN library "" "DEFINITION" "SOURCES;INCLUDE_TARGETS;OPTIONS")
    if(library_UNPARSED_ARGUMENTS)
        message(FATAL_ERROR "Unexpected arguments to target_metallib(${target}): ${library_UNPARSED_ARGUMENTS}")
    endif()
    if(NOT TARGET ${target})
        message(FATAL_ERROR "target_metallib(${target}) requires an existing consuming target")
    endif()

    # --- [INPUTS]

    if(NOT library_SOURCES)
        foreach(provider IN LISTS library_INCLUDE_TARGETS)
            get_property(kernels TARGET ${provider} PROPERTY SOURCE_SET_kernels)
            list(APPEND library_SOURCES ${kernels})
        endforeach()
    endif()
    if(NOT library_SOURCES OR NOT library_DEFINITION)
        message(FATAL_ERROR "target_metallib(${target}) requires Metal source files and the DEFINITION naming their library")
    endif()
    if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
        message(FATAL_ERROR "target_metallib(${target}) requires CMAKE_OSX_DEPLOYMENT_TARGET")
    endif()
    set(metal_config "${CMAKE_SOURCE_DIR}/.config/metal.cfg")
    set(include_directories "")
    foreach(include_target IN LISTS library_INCLUDE_TARGETS)
        get_property(roots TARGET ${include_target} PROPERTY HEADER_DIRS)
        list(APPEND include_directories ${roots})
    endforeach()
    list(REMOVE_DUPLICATES include_directories)
    list(TRANSFORM include_directories PREPEND "-I" OUTPUT_VARIABLE include_flags)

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
    set(metal_target ${driver} metal "-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}" "$<${debug_info}:-frecord-sources>")
    set(metal_compile
        ${metal_target}
        --config
        "${metal_config}"
        ${library_OPTIONS}
        "$<${debug_info}:-gline-tables-only>"
    )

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
    file(GENERATE OUTPUT "${compile_inputs}" CONTENT "${metal_version}\n${metal_compile}\n${include_flags}\n")

    set(units "")
    set(air_files "")
    foreach(source IN LISTS library_SOURCES)
        cmake_path(ABSOLUTE_PATH source NORMALIZE OUTPUT_VARIABLE unit)
        cmake_path(RELATIVE_PATH unit BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" OUTPUT_VARIABLE relative)
        set(air "${intermediates}.air/${relative}.air")
        cmake_path(GET air PARENT_PATH air_dir)
        set(depfile "${air}.d")
        add_custom_command(
            OUTPUT "${air}"
            COMMAND "${CMAKE_COMMAND}" -E make_directory "${air_dir}"
            COMMAND ${metal_compile} ${include_flags} -MMD -MF "${depfile}" -MQ "${air}" -c "${unit}" -o "${air}"
            DEPENDS "${unit}" "${metal_config}" "${compile_inputs}"
            DEPFILE "${depfile}"
            COMMAND_EXPAND_LISTS
            VERBATIM
        )
        list(APPEND units "${unit}")
        list(APPEND air_files "${air}")
    endforeach()

    # --- [LINKING]

    set(link_inputs "${intermediates}.link")
    set(metal_link ${metal_target} ${air_files} -o "${output}")
    file(GENERATE OUTPUT "${link_inputs}" CONTENT "${metal_version}\n${metal_link}\n")
    add_custom_command(OUTPUT "${output}" COMMAND "${CMAKE_COMMAND}" -E make_directory "${runtime}" COMMAND ${metal_link} DEPENDS ${air_files} "${link_inputs}" COMMAND_EXPAND_LISTS VERBATIM)
    add_custom_target(${metallib} DEPENDS "${output}" SOURCES ${units} "${metal_config}")

    target_sources(${target} PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${runtime}" FILES "${output}")
    target_compile_definitions(${target} PRIVATE "${library_DEFINITION}=\"${output}\"")
    add_dependencies(${target} ${metallib})
endfunction()
