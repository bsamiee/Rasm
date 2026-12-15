include_guard(GLOBAL)

# --- [OPERATIONS] ----------------------------------------------------------------------

function(rasm_test_metallib target)
    cmake_parse_arguments(PARSE_ARGV 1 library "" "DEFINITION" "SOURCES;INCLUDE_TARGETS;INCLUDE_DIRS;OPTIONS")
    if(library_UNPARSED_ARGUMENTS)
        message(FATAL_ERROR "Unexpected arguments to rasm_test_metallib(${target}): ${library_UNPARSED_ARGUMENTS}")
    endif()
    if(NOT TARGET ${target})
        message(FATAL_ERROR "rasm_test_metallib(${target}) requires an existing consuming target")
    endif()
    if(NOT library_SOURCES)
        message(FATAL_ERROR "rasm_test_metallib(${target}) requires at least one Metal source file")
    endif()
    if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
        message(FATAL_ERROR "rasm_test_metallib(${target}) requires CMAKE_OSX_DEPLOYMENT_TARGET")
    endif()
    cmake_path(SET repository NORMALIZE "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/../../../..")
    set(metal_config "${repository}/.config/metal.cfg")
    set(include_directories "")
    foreach(include_target IN LISTS library_INCLUDE_TARGETS)
        get_property(roots TARGET ${include_target} PROPERTY HEADER_DIRS)
        list(APPEND include_directories ${roots})
    endforeach()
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
        ${library_OPTIONS}
        "${deployment}"
        -gline-tables-only
        -frecord-sources
    )
    set(metallib ${target}-metallib)
    set(output "${CMAKE_CURRENT_BINARY_DIR}/${target}.metallib")
    set(compile_inputs "${CMAKE_CURRENT_BINARY_DIR}/${metallib}.compiler")
    file(GENERATE OUTPUT "${compile_inputs}" CONTENT "${metal_compiler}\n${metal_version}\n${metal_compile}\n${include_flags}\n")

    set(units "")
    set(air_files "")
    foreach(source IN LISTS library_SOURCES)
        cmake_path(ABSOLUTE_PATH source NORMALIZE OUTPUT_VARIABLE unit)
        cmake_path(RELATIVE_PATH unit BASE_DIRECTORY "${repository}" OUTPUT_VARIABLE relative)
        set(air "${CMAKE_CURRENT_BINARY_DIR}/${metallib}.air/${relative}.air")
        cmake_path(GET air PARENT_PATH air_dir)
        set(depfile "${air}.d")
        add_custom_command(
            OUTPUT "${air}"
            COMMAND "${CMAKE_COMMAND}" -E make_directory "${air_dir}"
            COMMAND ${metal_compile} ${include_flags} -MMD -MF "${depfile}" -MQ "${air}" -c "${unit}" -o "${air}"
            DEPENDS "${unit}" "${compile_inputs}" "${metal_compiler}"
            DEPFILE "${depfile}"
            COMMAND_EXPAND_LISTS
            VERBATIM
        )
        list(APPEND units "${unit}")
        list(APPEND air_files "${air}")
    endforeach()

    set(link_inputs "${CMAKE_CURRENT_BINARY_DIR}/${metallib}.link")
    file(CONFIGURE OUTPUT "${link_inputs}" CONTENT "@air_files@\n" @ONLY)
    add_custom_command(
        OUTPUT "${output}"
        COMMAND "${xcrun}" -sdk macosx metal "${deployment}" ${air_files} -o "${output}"
        DEPENDS ${air_files} "${link_inputs}"
        VERBATIM
    )
    add_custom_target(${metallib} DEPENDS "${output}" SOURCES ${units} "${metal_config}")

    if(NOT library_DEFINITION)
        set(library_DEFINITION RASM_TEST_METALLIB)
    endif()
    target_sources(${target} PRIVATE FILE_SET generated_artifacts TYPE SOURCES BASE_DIRS "${CMAKE_CURRENT_BINARY_DIR}" FILES "${output}")
    target_compile_definitions(${target} PRIVATE "${library_DEFINITION}=\"${output}\"")
    add_dependencies(${target} ${metallib})
endfunction()
