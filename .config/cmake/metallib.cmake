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
    set(config "${CMAKE_SOURCE_DIR}/.config/metal.cfg")
    set(arguments
        --config
        "${config}"
        "-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}"
        ${library_OPTIONS}
        "$<LIST:TRANSFORM,$<REMOVE_DUPLICATES:$<PATH:NORMAL_PATH,${includes}>>,PREPEND,-I>"
    )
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
            COMMAND "${node}" "${driver}" "${metal_toolchain}" "${CMAKE_SOURCE_DIR}" "${unit}" "${air}" "$<$<NOT:${debug_info}>:-strip-debug>" "${arguments}"
            DEPENDS
                "${unit}"
                "${config}"
                ${driver_sources}
                "${nx}/cpp/includes.ts"
                "${nx}/metal/textures/module.modulemap"
                "${nx}/metal/textures/textures.h"
            DEPFILE "${air}.d"
            COMMAND_EXPAND_LISTS
            VERBATIM
        )
    endforeach()
    return(PROPAGATE air_files)
endfunction()

function(stamp_units units folder)
    set(script "${CMAKE_SOURCE_DIR}/.config/cmake/digest.cmake")
    list(TRANSFORM units REPLACE "^([^/].*)$" "${CMAKE_CURRENT_SOURCE_DIR}/\\1")
    add_custom_command(
        OUTPUT "${folder}/digest" "${folder}/layout.metal"
        COMMAND
            "${CMAKE_COMMAND}" "-Dinterface_root=${CMAKE_SOURCE_DIR}" "-Dinterface_include=${CMAKE_SOURCE_DIR}/libs/cpp" "-Dinterface_headers=${units}" "-Dinterface_depfile=${folder}/dependencies"
            "-Dinterface_output=${folder}/digest;${folder}/layout.metal" "-Dinterface_content=@digest@;[[visible]] void layout_@digest@() {}" -P "${script}"
        DEPENDS ${units} "${script}"
        DEPFILE "${folder}/dependencies"
        VERBATIM
    )
    compile_metal("${folder}/layout.metal" "")
    return(PROPAGATE air_files)
endfunction()

function(target_metallib target)
    cmake_parse_arguments(PARSE_ARGN library "" "" "SOURCES;INCLUDE_TARGETS;OPTIONS;EMBEDDED_IN;INTERFACE")
    set(nx "${CMAKE_SOURCE_DIR}/products/developer/nx")
    set(driver "${nx}/metal/compile.node.ts")
    set(driver_sources "${driver}" "${nx}/metal/compiler.ts" "${nx}/cpp/content-store.ts")
    set(debug_info "$<NOT:$<CONFIG:Release>>")

    # --- [COMPILATION]

    set(air_files "")
    set(units "${library_SOURCES}")
    if(library_SOURCES)
        list(TRANSFORM library_INCLUDE_TARGETS REPLACE "^(.+)$" "$<TARGET_PROPERTY:\\1,INTERFACE_INCLUDE_DIRECTORIES>" OUTPUT_VARIABLE includes)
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

    set(published "")
    foreach(unit IN LISTS units)
        file(STRINGS "${unit}" stages REGEX "^MATERIAL_(FIELD_STAGE|STAGE|JOIN)\\(" LIMIT_COUNT 1)
        if(stages)
            list(APPEND published "${unit}")
        endif()
    endforeach()
    if(published)
        list(PREPEND published ${library_INTERFACE})
        list(TRANSFORM published REPLACE "^([^/].*)$" "${CMAKE_CURRENT_SOURCE_DIR}/\\1")
        if(NOT type STREQUAL EXECUTABLE)
            stamp_units("${published}" "${own}")
        endif()
        set(listing "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.json")
        set(folder "${CMAKE_SOURCE_DIR}/libs/cpp/graphics/materials")
        list(TRANSFORM published REPLACE "[^/]+$" "*.json" OUTPUT_VARIABLE documents)
        list(REMOVE_DUPLICATES documents)
        file(GLOB_RECURSE records CONFIGURE_DEPENDS "${folder}/*.h" "${folder}/*.json")
        file(GLOB documents CONFIGURE_DEPENDS ${documents})
        file(GLOB program CONFIGURE_DEPENDS "${folder}/listing.*" "${folder}/*.jq")
        add_custom_command(
            OUTPUT "${listing}"
            COMMAND "${CMAKE_COMMAND}" -E env "INTERFACE_DIGEST=${library_DIGEST}" "LISTING_DIGEST=${own}/digest" "${folder}/listing.sh" "${listing}" "${CMAKE_SOURCE_DIR}/libs/cpp" ${published}
            DEPENDS ${published} ${records} ${documents} ${library_DIGEST} "${own}/digest" ${program}
            VERBATIM
        )
        add_custom_target(${target}_listing ALL DEPENDS "${listing}")
        add_dependencies(${target} ${target}_listing)
    endif()

    # --- [LINKING]

    set(output "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.metallib")
    string(REGEX REPLACE "^.+$" CODEGEN codegen "${library_EMBEDDED_IN}")
    add_custom_command(
        OUTPUT "${output}"
        COMMAND "${node}" "${driver}" --link "${metal_toolchain}" "${CMAKE_SOURCE_DIR}" "${output}" "-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}" "$<${debug_info}:-frecord-sources>" -- ${air_files}
        DEPENDS ${air_files} ${driver_sources} ${codegen}
        COMMAND_EXPAND_LISTS
        VERBATIM
    )
    if(library_EMBEDDED_IN)
        set_property(SOURCE ${library_EMBEDDED_IN} APPEND PROPERTY OBJECT_DEPENDS "${output}")
    else()
        add_custom_target(${target}_metallib ALL DEPENDS "${output}")
        add_dependencies(${target} ${target}_metallib)
    endif()
endfunction()
