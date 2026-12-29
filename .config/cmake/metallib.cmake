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
set(metal_toolchain "${sdk} ${compiler}" CACHE INTERNAL "SDK build and Metal compiler that key stored shaders")
find_program(node node REQUIRED)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(compile_metal units includes)
    string(REGEX QUOTE built "${CMAKE_BINARY_DIR}/")
    set(folders "$<FILTER:$<REMOVE_DUPLICATES:$<PATH:NORMAL_PATH,${includes}>>,EXCLUDE,^${built}>")
    set(arguments ${metal_options} ${library_OPTIONS} "$<LIST:TRANSFORM,${folders},PREPEND,-I>")
    string(SHA256 variant "${arguments}")
    foreach(unit IN LISTS units)
        cmake_path(ABSOLUTE_PATH unit NORMALIZE)
        cmake_path(RELATIVE_PATH unit BASE_DIRECTORY "${CMAKE_SOURCE_DIR}" OUTPUT_VARIABLE relative)
        set(air "${CMAKE_BINARY_DIR}/metal/${variant}/${relative}.air")
        list(APPEND air_files "${air}")
        get_property(declared SOURCE "${air}" PROPERTY GENERATED)
        if(declared)
            continue()
        endif()
        add_custom_command(
            OUTPUT "${air}"
            COMMAND "${node}" "${driver}" "${metal_toolchain}" "${CMAKE_SOURCE_DIR}" "${textures}" "${unit}" "${air}" "${arguments}"
            DEPENDS "${unit}" "${metal_config}" ${driver_sources} ${texture_sources}
            DEPFILE "${air}.d"
            DEPENDS_EXPLICIT_ONLY
            COMMAND_EXPAND_LISTS
            VERBATIM
        )
    endforeach()
    return(PROPAGATE air_files)
endfunction()

function(target_metallib target)
    cmake_parse_arguments(PARSE_ARGN library "EMBED" "" "KERNELS;SOURCES;INCLUDE_TARGETS;OPTIONS;LINK_OPTIONS;LINK_LIBRARIES;EMBEDDED_IN;INTERFACE;FROM")
    list(TRANSFORM library_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/" REGEX "^[^/]")
    list(TRANSFORM library_INTERFACE PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/" REGEX "^[^/]")
    if(NOT library_KERNELS AND NOT library_SOURCES)
        get_property(library_KERNELS TARGET ${target} PROPERTY COMPONENTS)
    endif()
    set(providers ${library_INCLUDE_TARGETS} ${library_KERNELS})
    list(REMOVE_DUPLICATES providers)
    set(compilation "${CMAKE_SOURCE_DIR}/libs/typescript/developer/compilation")
    set(driver "${compilation}/metal/compile.ts")
    set(textures "${CMAKE_SOURCE_DIR}/.config/metal-textures")
    file(GLOB driver_sources CONFIGURE_DEPENDS "${compilation}/*.ts" "${compilation}/metal/*.ts")
    list(APPEND driver_sources "${CMAKE_SOURCE_DIR}/libs/typescript/system/files/clone-file.ts" "${CMAKE_SOURCE_DIR}/libs/typescript/observability/errors/system-error.ts")
    file(GLOB_RECURSE texture_sources CONFIGURE_DEPENDS "${textures}/*")
    if(CMAKE_CXX_CLANG_TIDY)
        set(released "1")
    else()
        set(released "$<CONFIG:Release>")
    endif()

    set(metal_config .config/metal.cfg)
    set(metal_options --config "${metal_config}" "-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}")
    cmake_path(ABSOLUTE_PATH metal_config BASE_DIRECTORY "${CMAKE_SOURCE_DIR}")

    # --- [COMPILATION]

    set(air_files "")
    set(units ${library_SOURCES})
    list(TRANSFORM providers REPLACE "^(.+)$" "$<TARGET_PROPERTY:\\1,INTERFACE_INCLUDE_DIRECTORIES>" OUTPUT_VARIABLE includes)
    compile_metal("${library_SOURCES}" "${includes}")
    foreach(provider IN LISTS library_KERNELS)
        get_property(kernels TARGET ${provider} PROPERTY SOURCE_SET_kernels)
        list(APPEND units ${kernels})
        compile_metal("${kernels}" "$<TARGET_PROPERTY:${provider},INTERFACE_INCLUDE_DIRECTORIES>")
    endforeach()

    foreach(provider IN LISTS providers)
        get_property(functions TARGET ${provider} PROPERTY SOURCE_SET_shader_functions)
        compile_metal("${functions}" "$<TARGET_PROPERTY:${provider},INTERFACE_INCLUDE_DIRECTORIES>")
    endforeach()

    # --- [LAYOUT]

    set(digests "")
    foreach(package IN LISTS providers target)
        get_property(type TARGET ${package} PROPERTY TYPE)
        get_property(sets TARGET ${package} PROPERTY INTERFACE_HEADER_SETS)
        if(type STREQUAL SHARED_LIBRARY AND sets)
            interface_digest(${package})
            compile_metal("${interface_layout}" "")
            list(APPEND digests "${interface_digest}")
        endif()
    endforeach()
    set(own "${CMAKE_BINARY_DIR}/interface/${target}/shaders")
    set(stamped ${library_INTERFACE})
    if(type STREQUAL EXECUTABLE)
        set(stamped ${units})
        target_link_options(${target} PRIVATE "LINKER:-sectcreate,__TEXT,__layout,${own}/digest")
        set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${own}/digest")
    endif()
    if(stamped)
        digest_headers("${own}" "${CMAKE_SOURCE_DIR}" "$<REMOVE_DUPLICATES:${includes}>" "${stamped}")
        compile_metal("${own}/layout.metal" "")
    endif()
    list(REMOVE_DUPLICATES air_files)

    # --- [LISTING]

    if(library_INTERFACE)
        list(GET digests 0 digest)
        set(listing "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.json")
        get_property(headers TARGET ${target} PROPERTY HEADER_SET)
        list(FILTER headers INCLUDE REGEX "[.]h$")
        package_listing("${listing}" INTERFACE_DIGEST "${digest}" DIGEST "${own}/digest" PACKAGES "${CMAKE_CURRENT_SOURCE_DIR}" FROM ${library_FROM} HEADERS ${headers})
        add_custom_target(${target}_listing ALL DEPENDS "${listing}" SOURCES "${listing}")
        add_dependencies(${target} ${target}_listing)
    endif()

    # --- [LINKING]

    set(output "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.metallib")
    set(input "${output}")
    set(strip -S --compress-sections=MODULE_LIST)
    get_property(script TARGET ${target} PROPERTY METAL_PIPELINE_SCRIPT)
    if(script)
        set(intermediate "$<${released}:${CMAKE_CURRENT_BINARY_DIR}/${target}.metallib>")
        set(input "$<IF:${released},${intermediate},${output}>")
        set(destination "-o=${output}")
        compile_metal_archive(${target})
    endif()
    list(TRANSFORM library_LINK_LIBRARIES REPLACE "^(.+)$" "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/\\1.metallib" OUTPUT_VARIABLE linked)
    string(REGEX REPLACE "^.+$" CODEGEN codegen "${library_EMBEDDED_IN}")
    add_custom_command(
        OUTPUT "${output}"
        BYPRODUCTS "$<${released}:${output}sym>" ${intermediate}
        COMMAND "${node}" "${driver}" --link "${metal_toolchain}" "${CMAKE_SOURCE_DIR}" "${input}" ${metal_options} -frecord-sources ${library_LINK_OPTIONS} -- ${air_files} ${linked}
        COMMAND "$<${released}:${xcrun};--sdk;macosx;metal-dsymutil;--flat;--remove-source;-o;${output}sym;${input}>"
        COMMAND "$<${released}:${xcrun};--sdk;macosx;metal-strip;${strip};${destination};${input}>"
        DEPENDS ${air_files} ${linked} "${metal_config}" ${driver_sources} ${codegen}
        DEPENDS_EXPLICIT_ONLY
        COMMAND_EXPAND_LISTS
        VERBATIM
    )
    set_property(DIRECTORY APPEND PROPERTY SHADER_SYMBOLS "${output}sym")
    if(library_EMBED)
        if(CMAKE_CXX_CLANG_TIDY)
            add_custom_target(${target}_embedded DEPENDS "${output}")
        else()
            target_sources(${target} PRIVATE "${output}")
        endif()
        target_link_options(${target} PRIVATE "LINKER:-sectcreate,__TEXT,__metallib,${output}")
        set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${output}")
    elseif(library_EMBEDDED_IN)
        set_property(SOURCE ${library_EMBEDDED_IN} APPEND PROPERTY OBJECT_DEPENDS "${output}")
        set_property(SOURCE ${library_EMBEDDED_IN} APPEND PROPERTY COMPILE_OPTIONS "--embed-dir=${CMAKE_RUNTIME_OUTPUT_DIRECTORY}")
        set_property(DIRECTORY APPEND PROPERTY EMBEDDED_SHADERS "${library_SOURCES}")
    else()
        add_custom_target(${target}_metallib ALL DEPENDS "${output}")
        if(NOT CMAKE_CXX_CLANG_TIDY)
            add_dependencies(${target} ${target}_metallib)
        elseif(type STREQUAL INTERFACE_LIBRARY)
            set_property(TARGET ${target} APPEND PROPERTY INTERFACE_LINK_DEPENDS "${output}")
        else()
            set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${output}")
        endif()
    endif()
endfunction()

function(target_metal_archive target)
    find_program(script_shell bash REQUIRED)
    cmake_parse_arguments(PARSE_ARGV 1 pipelines "" "FROM;TIMINGS" "SOURCES")
    if(pipelines_FROM)
        set(script "${CMAKE_CURRENT_BINARY_DIR}/${target}.mtl4-json")
        set(recipe "${CMAKE_CURRENT_SOURCE_DIR}/${pipelines_FROM}")
        set(timings "${CMAKE_CURRENT_SOURCE_DIR}/${pipelines_TIMINGS}")
        add_custom_command(
            OUTPUT "${script}"
            COMMAND "${script_shell}" -c [[jq -nRc --rawfile timings "$1" -f "$2" "${@:4}" > "$3"]] pipelines "${timings}" "${recipe}" "${script}" ${pipelines_SOURCES}
            DEPENDS "${timings}" "${recipe}" ${pipelines_SOURCES}
            DEPENDS_EXPLICIT_ONLY
            VERBATIM
        )
        add_custom_target(${target}_capture DEPENDS "${script}")
    else()
        set(script "${CMAKE_CURRENT_SOURCE_DIR}/pipelines.mtl4-json")
    endif()
    set_property(TARGET ${target} PROPERTY METAL_PIPELINE_SCRIPT "${script}")
    if(BUILD_TESTING AND NOT CMAKE_CXX_CLANG_TIDY AND NOT pipelines_FROM)
        set(folder "${CMAKE_BINARY_DIR}/metal/archives/${target}")
        set(capture "")
        foreach(program IN LISTS pipelines_UNPARSED_ARGUMENTS)
            list(
                APPEND capture
                COMMAND
                "${CMAKE_COMMAND}"
                -E
                env
                "METAL_PIPELINE_SCRIPTS=${folder}"
                "$<TARGET_FILE:${program}>"
            )
        endforeach()
        add_custom_target(
            ${target}_capture
            COMMAND "${CMAKE_COMMAND}" -E rm -rf "${folder}"
            COMMAND "${CMAKE_COMMAND}" -E make_directory "${folder}" ${capture}
            COMMAND "${script_shell}" -c [[jq -seS -f "$1" "$2"/*.mtl4-json > "$2/script"]] capture "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/pipelines.jq" "${folder}"
            COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${folder}/script" "${script}"
            COMMAND "${CMAKE_COMMAND}" -E rm -rf "${folder}"
            VERBATIM
        )
    endif()
endfunction()

function(compile_metal_archive target)
    set(archive "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.mtl4archive")
    set(library "${CMAKE_CURRENT_BINARY_DIR}/${target}.archive.metallib")
    set(symbols [=[jq -r '[.function_descriptors.library_function_descriptors[]?.name, (.. | strings | select(startswith("#")) | .[1:])] | unique[] | "--keep-symbol=" + .' "$1" > "$2"]=])
    add_custom_command(
        OUTPUT "${archive}"
        BYPRODUCTS "${library}" "${library}.rsp"
        COMMAND "${script_shell}" -c "${symbols}" archive "${script}" "${library}.rsp"
        COMMAND "${xcrun}" --sdk macosx metal-objcopy "@${library}.rsp" "${input}" "${library}"
        COMMAND "$<${released}:${xcrun};--sdk;macosx;metal-strip;${strip};${library}>"
        COMMAND
            "${CMAKE_COMMAND}" -E time "${xcrun}" --sdk macosx metal-tt -gpu-family metal4 -time-report -compress-resources -macos-version-min "${CMAKE_OSX_DEPLOYMENT_TARGET}" "${library}" "${script}"
            -o "${archive}"
        COMMAND wc -c "${archive}"
        DEPENDS "${output}" "${script}"
        DEPENDS_EXPLICIT_ONLY
        COMMAND_EXPAND_LISTS
        VERBATIM
    )
    add_custom_target(${target}_archive DEPENDS "${archive}")
endfunction()
