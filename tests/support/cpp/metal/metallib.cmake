include_guard(GLOBAL)

# --- [OPERATIONS] ----------------------------------------------------------------------

function(rasm_test_metallib target output)
    cmake_parse_arguments(PARSE_ARGV 2 library "" "" "SOURCES;INCLUDE_DIRS")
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
    set(include_roots "")
    foreach(root IN ITEMS "${repository}/libs/cpp" ${library_INCLUDE_DIRS})
        cmake_path(ABSOLUTE_PATH root NORMALIZE OUTPUT_VARIABLE absolute)
        list(APPEND include_roots "-I${absolute}")
    endforeach()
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
    set(compiler_stamp "${CMAKE_CURRENT_BINARY_DIR}/${target}.compiler")
    file(CONFIGURE OUTPUT "${compiler_stamp}" CONTENT "${metal_compiler}\n${metal_version}\n" @ONLY)
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${metal_compiler}")
    cmake_path(GET output PARENT_PATH output_dir)
    set(air_files "")
    foreach(source IN LISTS library_SOURCES)
        cmake_path(ABSOLUTE_PATH source NORMALIZE OUTPUT_VARIABLE unit)
        cmake_path(RELATIVE_PATH unit BASE_DIRECTORY "${repository}" OUTPUT_VARIABLE relative)
        set(air "${CMAKE_CURRENT_BINARY_DIR}/${target}.air/${relative}.air")
        cmake_path(GET air PARENT_PATH air_dir)
        add_custom_command(
            OUTPUT "${air}"
            COMMAND "${CMAKE_COMMAND}" -E make_directory "${air_dir}"
            COMMAND
                "${xcrun}" -sdk macosx metal --config "${metal_config}" "-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}" ${include_roots} -gline-tables-only -frecord-sources -MMD -MF "${air}.d"
                -MT "${air}" -c "${unit}" -o "${air}"
            DEPENDS "${unit}" "${metal_config}" "${compiler_stamp}" "${metal_compiler}"
            DEPFILE "${air}.d"
            VERBATIM
        )
        list(APPEND air_files "${air}")
    endforeach()
    add_custom_command(
        OUTPUT "${output}"
        COMMAND "${CMAKE_COMMAND}" -E make_directory "${output_dir}"
        COMMAND "${xcrun}" -sdk macosx metal "-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}" ${air_files} -o "${output}"
        DEPENDS ${air_files}
        VERBATIM
    )
    add_custom_target(${target} DEPENDS "${output}")
endfunction()
