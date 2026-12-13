include_guard(GLOBAL)

# --- [OPERATIONS] ----------------------------------------------------------------------

function(rasm_test_metallib target output)
    cmake_parse_arguments(PARSE_ARGV 2 library "" "" "SOURCES;INCLUDE_TARGETS;INCLUDE_DIRS")
    if(library_UNPARSED_ARGUMENTS)
        message(FATAL_ERROR "Unexpected arguments to rasm_test_metallib(${target}): ${library_UNPARSED_ARGUMENTS}")
    endif()
    if(NOT library_SOURCES)
        message(FATAL_ERROR "rasm_test_metallib(${target}) requires at least one Metal source file")
    endif()
    if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
        message(FATAL_ERROR "rasm_test_metallib(${target}) requires CMAKE_OSX_DEPLOYMENT_TARGET")
    endif()
    cmake_path(SET repository NORMALIZE "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/../../../..")
    set(metal_config "${repository}/.config/xcode/metal.cfg")
    set(include_directories "")
    foreach(include_target IN LISTS library_INCLUDE_TARGETS)
        get_property(roots TARGET ${include_target} PROPERTY HEADER_DIRS)
        list(APPEND include_directories ${roots})
    endforeach()
    if(NOT library_INCLUDE_TARGETS)
        list(APPEND include_directories "${repository}/libs/cpp")
    endif()
    foreach(root IN LISTS library_INCLUDE_DIRS)
        cmake_path(ABSOLUTE_PATH root NORMALIZE OUTPUT_VARIABLE absolute)
        list(APPEND include_directories "${absolute}")
    endforeach()
    list(REMOVE_DUPLICATES include_directories)
    list(TRANSFORM include_directories PREPEND "-I" OUTPUT_VARIABLE include_flags)

    find_program(xcrun xcrun REQUIRED)
    get_property(metal_compiler GLOBAL PROPERTY rasm_test_metal_compiler)
    get_property(metal_version GLOBAL PROPERTY rasm_test_metal_version)
    if(NOT metal_compiler OR NOT metal_version)
        execute_process(
            COMMAND "${xcrun}" -sdk macosx --find metal
            OUTPUT_VARIABLE metal_compiler
            OUTPUT_STRIP_TRAILING_WHITESPACE
            COMMAND_ERROR_IS_FATAL ANY
        )
        execute_process(
            COMMAND "${xcrun}" -sdk macosx metal --version
            OUTPUT_VARIABLE metal_version
            OUTPUT_STRIP_TRAILING_WHITESPACE
            COMMAND_ERROR_IS_FATAL ANY
        )
        set_property(GLOBAL PROPERTY rasm_test_metal_compiler "${metal_compiler}")
        set_property(GLOBAL PROPERTY rasm_test_metal_version "${metal_version}")
    endif()
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${metal_compiler}")
    set(deployment "-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}")
    set(metal_compile
        "${xcrun}"
        -sdk
        macosx
        metal
        --config
        "${metal_config}"
        "${deployment}"
        -gline-tables-only
        -frecord-sources
    )
    set(compile_inputs "${CMAKE_CURRENT_BINARY_DIR}/${target}.compiler")
    file(GENERATE OUTPUT "${compile_inputs}" CONTENT "${metal_compiler}\n${metal_version}\n${metal_compile}\n${include_flags}\n")

    cmake_path(GET output PARENT_PATH output_dir)
    set(units "")
    set(air_files "")
    set(depfiles "")
    set(scan_commands "")
    foreach(source IN LISTS library_SOURCES)
        cmake_path(ABSOLUTE_PATH source NORMALIZE OUTPUT_VARIABLE unit)
        cmake_path(RELATIVE_PATH unit BASE_DIRECTORY "${repository}" OUTPUT_VARIABLE relative)
        set(air "${CMAKE_CURRENT_BINARY_DIR}/${target}.air/${relative}.air")
        cmake_path(GET air PARENT_PATH air_dir)
        set(depfile "${air}.d")
        list(
            APPEND scan_commands
            COMMAND
            "${CMAKE_COMMAND}"
            -E
            make_directory
            "${air_dir}"
            COMMAND
            ${metal_compile}
            "${include_flags}"
            -M
            -MQ
            "${air}"
            -MF
            "${depfile}.tmp"
            "${unit}"
            COMMAND
            "${CMAKE_COMMAND}"
            -E
            copy_if_different
            "${depfile}.tmp"
            "${depfile}"
            COMMAND
            "${CMAKE_COMMAND}"
            -E
            rm
            "${depfile}.tmp"
        )
        add_custom_command(
            OUTPUT "${air}"
            COMMAND ${metal_compile} "${include_flags}" -c "${unit}" -o "${air}"
            DEPENDS "${unit}" "${metal_config}" "${compile_inputs}" "${metal_compiler}" "${depfile}"
            DEPFILE "${depfile}"
            COMMAND_EXPAND_LISTS
            VERBATIM
        )
        list(APPEND units "${unit}")
        list(APPEND air_files "${air}")
        list(APPEND depfiles "${depfile}")
    endforeach()
    add_custom_target(${target}-includes ${scan_commands} BYPRODUCTS ${depfiles} COMMAND_EXPAND_LISTS VERBATIM)

    set(link_inputs "${CMAKE_CURRENT_BINARY_DIR}/${target}.link")
    file(CONFIGURE OUTPUT "${link_inputs}" CONTENT "@air_files@\n" @ONLY)
    add_custom_command(
        OUTPUT "${output}"
        COMMAND "${CMAKE_COMMAND}" -E make_directory "${output_dir}"
        COMMAND "${xcrun}" -sdk macosx metal "${deployment}" ${air_files} -o "${output}"
        DEPENDS ${air_files} "${link_inputs}"
        VERBATIM
    )
    add_custom_target(${target} DEPENDS "${output}" SOURCES ${units} "${metal_config}")
    add_dependencies(${target} ${target}-includes)
endfunction()
