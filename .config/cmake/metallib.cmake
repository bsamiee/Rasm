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
    set(arguments ${metal_options} ${library_OPTIONS} "$<LIST:TRANSFORM,$<REMOVE_DUPLICATES:$<PATH:NORMAL_PATH,${includes}>>,PREPEND,-I>")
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
            COMMAND_EXPAND_LISTS
            VERBATIM
        )
    endforeach()
    return(PROPAGATE air_files)
endfunction()

function(stamp_units units folder)
    set(script "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/digest.cmake")
    list(TRANSFORM units REPLACE "^([^/].*)$" "${CMAKE_CURRENT_SOURCE_DIR}/\\1")
    add_custom_command(
        OUTPUT "${folder}/digest" "${folder}/layout.metal"
        COMMAND
            "${CMAKE_COMMAND}" "-Dinterface_root=${CMAKE_SOURCE_DIR}" "-Dinterface_include=$<REMOVE_DUPLICATES:${includes}>" "-Dinterface_headers=${units}" "-Dinterface_depfile=${folder}/dependencies"
            "-Dinterface_output=${folder}/digest;${folder}/layout.metal" "-Dinterface_content=@digest@;[[visible]] void layout_@digest@() {}" -P "${script}"
        DEPENDS ${units} "${script}"
        DEPFILE "${folder}/dependencies"
        VERBATIM
    )
    compile_metal("${folder}/layout.metal" "")
    return(PROPAGATE air_files)
endfunction()

function(target_metallib target)
    cmake_parse_arguments(PARSE_ARGN library "" "LISTING" "SOURCES;INCLUDE_TARGETS;OPTIONS;LINK_OPTIONS;LINK_LIBRARIES;EMBEDDED_IN;INTERFACE")
    set(compilation "${CMAKE_SOURCE_DIR}/libs/typescript/developer/compilation")
    set(driver "${compilation}/metal/compile.ts")
    set(textures "${CMAKE_SOURCE_DIR}/.config/metal-textures")
    file(GLOB driver_sources CONFIGURE_DEPENDS "${compilation}/*.ts" "${compilation}/metal/*.ts")
    list(APPEND driver_sources "${CMAKE_SOURCE_DIR}/libs/typescript/system/files/clone-file.ts" "${CMAKE_SOURCE_DIR}/libs/typescript/observability/errors/system-error.ts")
    file(GLOB texture_sources CONFIGURE_DEPENDS "${textures}/*")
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
    set(units "${library_SOURCES}")
    list(TRANSFORM library_INCLUDE_TARGETS REPLACE "^(.+)$" "$<TARGET_PROPERTY:\\1,INTERFACE_INCLUDE_DIRECTORIES>" OUTPUT_VARIABLE includes)
    if(library_SOURCES)
        compile_metal("${library_SOURCES}" "${includes}")
    else()
        foreach(provider IN LISTS library_INCLUDE_TARGETS)
            get_property(kernels TARGET ${provider} PROPERTY SOURCE_SET_kernels)
            list(APPEND units ${kernels})
            compile_metal("${kernels}" "$<TARGET_PROPERTY:${provider},INTERFACE_INCLUDE_DIRECTORIES>")
        endforeach()
    endif()

    # --- [LAYOUT]

    set(library_DIGEST "")
    foreach(package IN LISTS library_INCLUDE_TARGETS target)
        get_property(type TARGET ${package} PROPERTY TYPE)
        get_property(sets TARGET ${package} PROPERTY INTERFACE_HEADER_SETS)
        if(type STREQUAL SHARED_LIBRARY AND sets)
            interface_digest(${package})
            compile_metal("${interface_layout}" "")
            list(APPEND library_DIGEST "${interface_digest}")
        endif()
    endforeach()
    get_property(type TARGET ${target} PROPERTY TYPE)
    set(own "${CMAKE_BINARY_DIR}/interface/${target}/listing")
    if(type STREQUAL EXECUTABLE)
        set(own "${CMAKE_BINARY_DIR}/interface/${target}")
        stamp_units("${units}" "${own}")
        target_link_options(${target} PRIVATE "LINKER:-sectcreate,__TEXT,__layout,${own}/digest")
        set_property(TARGET ${target} APPEND PROPERTY LINK_DEPENDS "${own}/digest")
    endif()
    list(REMOVE_DUPLICATES air_files)
    list(POP_FRONT library_DIGEST library_DIGEST)

    # --- [LISTING]

    if(library_LISTING)
        if(NOT type STREQUAL EXECUTABLE)
            stamp_units("${library_INTERFACE}" "${own}")
        endif()
        set(listing "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.json")
        cmake_language(CALL ${library_LISTING} "${listing}" "${library_DIGEST}" "${own}/digest" ${library_INTERFACE})
        add_custom_target(${target}_listing ALL DEPENDS "${listing}" SOURCES "${listing}")
        add_dependencies(${target} ${target}_listing)
    endif()

    # --- [LINKING]

    set(output "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.metallib")
    list(TRANSFORM library_LINK_LIBRARIES REPLACE "^(.+)$" "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/\\1.metallib" OUTPUT_VARIABLE linked)
    string(REGEX REPLACE "^.+$" CODEGEN codegen "${library_EMBEDDED_IN}")
    add_custom_command(
        OUTPUT "${output}"
        BYPRODUCTS "$<${released}:${output}sym>"
        COMMAND "${node}" "${driver}" --link "${metal_toolchain}" "${CMAKE_SOURCE_DIR}" "${output}" ${metal_options} -frecord-sources ${library_LINK_OPTIONS} -- ${air_files} ${linked}
        COMMAND "$<${released}:${xcrun};--sdk;macosx;metal-dsymutil;--flat;--remove-source;${output}>"
        DEPENDS ${air_files} ${linked} "${metal_config}" ${driver_sources} ${codegen}
        COMMAND_EXPAND_LISTS
        VERBATIM
    )
    if(library_EMBEDDED_IN)
        set_property(SOURCE ${library_EMBEDDED_IN} APPEND PROPERTY OBJECT_DEPENDS "${output}")
        set_property(SOURCE ${library_EMBEDDED_IN} APPEND PROPERTY COMPILE_OPTIONS "--embed-dir=${CMAKE_RUNTIME_OUTPUT_DIRECTORY}")
        set_property(SOURCE ${library_SOURCES} PROPERTY EMBEDDED_SHADER ON)
    else()
        add_custom_target(${target}_metallib ALL DEPENDS "${output}")
        add_dependencies(${target} ${target}_metallib)
    endif()
endfunction()

function(target_metal_archive target)
    find_program(jq jq REQUIRED)
    set(archive "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.mtl4archive")
    set(captured "${CMAKE_BINARY_DIR}/metal/archives/${target}.captured.mtl4-json")
    set(script "${CMAKE_BINARY_DIR}/metal/archives/${target}.mtl4-json")
    set(placed [[.libraries |= map(.path = $folder + "/" + ((.path | tostring | split("/") | last // "" | select(endswith(".metallib"))) // $own))]])
    file(MAKE_DIRECTORY "${CMAKE_BINARY_DIR}/metal/archives")
    add_custom_command(
        OUTPUT "${archive}"
        COMMAND ${ARGN} "${captured}"
        COMMAND "${jq}" --arg folder "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}" --arg own "${target}.metallib" "${placed}" "${captured}" > "${script}"
        COMMAND "${xcrun}" --sdk macosx metal-tt -macos-version-min "${CMAKE_OSX_DEPLOYMENT_TARGET}" "${script}" -o "${archive}"
        DEPENDS "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.metallib" "${ARGV1}"
        VERBATIM
    )
    add_custom_target(${target}_archive DEPENDS "${archive}")
endfunction()
