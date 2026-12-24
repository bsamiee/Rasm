include_guard(GLOBAL)

# --- [COMPILER] -------------------------------------------------------------------------

find_program(xcrun xcrun REQUIRED)
execute_process(
    COMMAND "${xcrun}" --sdk macosx metal --version
    OUTPUT_VARIABLE compiler
    OUTPUT_STRIP_TRAILING_WHITESPACE
    COMMAND_ERROR_IS_FATAL ANY
)
execute_process(COMMAND "${xcrun}" --sdk macosx --show-sdk-build-version OUTPUT_VARIABLE sdk OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
string(REGEX MATCH "^[^\n]*" compiler "${compiler}")
file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/metal-version" CONTENT "${sdk}\n${compiler}\n" @ONLY)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(compile_metal units includes)
    set(config "${CMAKE_SOURCE_DIR}/.config/metal.cfg")
    string(MAKE_C_IDENTIFIER "${library_OPTIONS}" variant)
    foreach(unit IN LISTS units)
        cmake_path(ABSOLUTE_PATH unit NORMALIZE)
        cmake_path(RELATIVE_PATH unit BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" OUTPUT_VARIABLE relative)
        set(air "${CMAKE_BINARY_DIR}/metal${variant}/${relative}.air")
        list(APPEND air_files "${air}")
        get_property(declared SOURCE "${air}" PROPERTY GENERATED)
        if(declared)
            continue()
        endif()
        add_custom_command(
            OUTPUT "${air}"
            COMMAND
                ${metal} --config "${config}" ${library_OPTIONS} "$<${debug_info}:-gline-tables-only>" "$<LIST:TRANSFORM,$<REMOVE_DUPLICATES:$<PATH:NORMAL_PATH,${includes}>>,PREPEND,-I>" -MMD -MF
                "${air}.d" -MQ "${air}" -c "${unit}" -o "${air}"
            DEPENDS "${unit}" "${config}" "${CMAKE_BINARY_DIR}/metal-version"
            DEPFILE "${air}.d"
            COMMAND_EXPAND_LISTS
            VERBATIM
        )
    endforeach()
    return(PROPAGATE air_files)
endfunction()

function(target_metallib target)
    cmake_parse_arguments(PARSE_ARGN library "" "" "SOURCES;INCLUDE_TARGETS;OPTIONS;EMBEDDED_IN")
    set(debug_info "$<NOT:$<CONFIG:Release>>")
    set(metal
        "${xcrun}"
        --sdk
        macosx
        metal
        "-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}"
        "$<${debug_info}:-frecord-sources>"
    )

    # --- [COMPILATION]

    set(air_files "")
    if(library_SOURCES)
        list(TRANSFORM library_INCLUDE_TARGETS REPLACE "^(.+)$" "$<TARGET_PROPERTY:\\1,INTERFACE_INCLUDE_DIRECTORIES>" OUTPUT_VARIABLE includes)
        compile_metal("${library_SOURCES}" "${includes}")
    else()
        foreach(provider IN LISTS library_INCLUDE_TARGETS)
            get_property(kernels TARGET ${provider} PROPERTY SOURCE_SET_kernels)
            compile_metal("${kernels}" "$<TARGET_PROPERTY:${provider},INTERFACE_INCLUDE_DIRECTORIES>")
        endforeach()
    endif()

    # --- [LINKING]

    set(output "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.metallib")
    add_custom_command(OUTPUT "${output}" COMMAND ${metal} ${air_files} -o "${output}" DEPENDS ${air_files} "${CMAKE_BINARY_DIR}/metal-version" COMMAND_EXPAND_LISTS VERBATIM)
    if(library_EMBEDDED_IN)
        set_property(SOURCE ${library_EMBEDDED_IN} APPEND PROPERTY OBJECT_DEPENDS "${output}")
    else()
        add_custom_target(${target}_metallib ALL DEPENDS "${output}")
    endif()
endfunction()
