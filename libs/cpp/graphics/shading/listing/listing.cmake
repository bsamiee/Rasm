# --- [OPERATIONS] -----------------------------------------------------------------------

function(package_listing output)
    find_program(script_shell bash HINTS ENV ProgramFiles ENV LOCALAPPDATA PATH_SUFFIXES Git/bin Programs/Git/bin REQUIRED)
    cmake_parse_arguments(PARSE_ARGV 1 listing "" "INTERFACE_DIGEST;DIGEST;INCLUDES" "EXPORTS;PACKAGES;FROM;DEPENDS")
    set(program "${CMAKE_CURRENT_FUNCTION_LIST_DIR}")
    set(packages ${listing_PACKAGES} ${listing_FROM})
    list(TRANSFORM packages PREPEND "${program}/../../../" REGEX "^[^/:]+(/|$)")
    list(APPEND packages "${program}/..")
    file(GLOB inputs CONFIGURE_DEPENDS "${program}/*")
    set(patterns "")
    set(declarations "")
    if(output MATCHES "declarations[.]json$")
        set(inputs "${program}/declarations.jq" "${program}/listing.sh")
        set(patterns *.h)
    else()
        string(SHA256 key "${listing_INCLUDES}|${packages}")
        set(declarations "${CMAKE_CURRENT_BINARY_DIR}/${key}/declarations.json")
        get_property(declared SOURCE "${declarations}" PROPERTY GENERATED)
        if(NOT declared)
            package_listing("${declarations}" PACKAGES ${listing_PACKAGES} FROM ${listing_FROM} INCLUDES "${listing_INCLUDES}")
        endif()
        if(NOT output MATCHES "[.]cpp$")
            set(patterns *.json listing.jq)
        endif()
    endif()
    string(REGEX QUOTE built "${CMAKE_BINARY_DIR}/")
    foreach(pattern IN LISTS patterns)
        list(TRANSFORM packages APPEND "/${pattern}" OUTPUT_VARIABLE files)
        file(GLOB_RECURSE files CONFIGURE_DEPENDS ${files})
        list(FILTER files EXCLUDE REGEX "^${built}")
        list(APPEND inputs ${files})
    endforeach()
    list(JOIN listing_EXPORTS " " exports)
    add_custom_command(
        OUTPUT "${output}"
        COMMAND
            "${CMAKE_COMMAND}" -E env "INTERFACE_DIGEST=${listing_INTERFACE_DIGEST}" "LISTING_DIGEST=${listing_DIGEST}" "LISTING_EXPORTS=${exports}" "LISTING_DECLARATIONS=${declarations}"
            "LISTING_DEPFILE=${output}.d" "${script_shell}" "${program}/listing.sh" "${output}" "${listing_INCLUDES}" "${listing_PACKAGES}" ${listing_FROM}
        DEPENDS ${declarations} ${inputs} ${listing_DEPENDS} ${listing_INTERFACE_DIGEST} ${listing_DIGEST}
        DEPFILE "${output}.d"
        CODEGEN
        VERBATIM
    )
endfunction()

# --- [TARGETS]

function(listed_folders target)
    get_property(source TARGET ${target} PROPERTY SOURCE_DIR)
    get_property(roots TARGET ${target} PROPERTY HEADER_DIRS)
    list(TRANSFORM roots PREPEND "${source}/" REGEX "^[^/:]+(/|$)")
    set(folders "")
    foreach(folder IN LISTS ARGN)
        list(TRANSFORM roots APPEND "/${folder}" OUTPUT_VARIABLE found)
        file(GLOB found ${found})
        list(APPEND folders ${found})
    endforeach()
    set(root "${CMAKE_CURRENT_BINARY_DIR}/${target}")
    set(includes "$<TARGET_PROPERTY:${target},INTERFACE_INCLUDE_DIRECTORIES>")
    return(PROPAGATE folders root includes)
endfunction()

function(target_presets target folder)
    listed_folders(${target} ${folder})
    package_listing("${root}/${folder}/presets.h" PACKAGES ${folders} INCLUDES "${includes}" ${ARGN})
    get_property(type TARGET ${target} PROPERTY TYPE)
    string(REGEX MATCH "^INTERFACE|PUBLIC$" scope "${type}PUBLIC")
    target_sources(
        ${target}
        ${scope}
        FILE_SET presets
        TYPE
        HEADERS
        BASE_DIRS
        "${root}"
        FILES
        "${root}/${folder}/presets.h"
    )
endfunction()

function(target_limits target folder)
    listed_folders(${target} ${folder})
    package_listing("${root}/limits.cpp" PACKAGES ${folders} INCLUDES "${includes}")
    set_source_files_properties("${root}/limits.cpp" PROPERTIES SKIP_LINTING ON)
    target_sources(${target} PRIVATE "${root}/limits.cpp")
endfunction()

function(target_listing target)
    cmake_parse_arguments(PARSE_ARGV 1 library "" "SWIFT" "EXPORTS;FROM")
    get_property(components TARGET ${target} PROPERTY COMPONENTS)
    get_property(built TARGET ${target} PROPERTY RUNTIME_OUTPUT_DIRECTORY)
    listed_folders(${target} ${library_UNPARSED_ARGUMENTS})
    if(NOT components)
        target_presets(${target} ${library_UNPARSED_ARGUMENTS} FROM ${library_FROM})
    endif()
    get_property(presets TARGET ${target} PROPERTY HEADER_SET_presets)
    foreach(component IN LISTS components)
        get_property(folder TARGET ${component} PROPERTY SOURCE_DIR)
        get_property(headers TARGET ${component} PROPERTY HEADER_SET_presets)
        get_property(base TARGET ${component} PROPERTY HEADER_DIRS_presets)
        list(APPEND folders "${folder}")
        list(APPEND presets ${headers})
        if(headers)
            target_sources(${target} INTERFACE FILE_SET presets TYPE HEADERS BASE_DIRS ${base} FILES ${headers})
        endif()
    endforeach()
    set(digest "")
    if(COMMAND interface_digest)
        interface_digest(${target})
        set(digest INTERFACE_DIGEST "${interface_digest}" DIGEST "${interface_digest}")
    endif()
    if(NOT built)
        set(built "${root}")
    endif()
    set(outputs "${built}/${target}.json")
    if(library_SWIFT)
        list(APPEND outputs "${root}/Presets.swift")
        target_sources(${library_SWIFT} PRIVATE "${root}/Presets.swift")
    endif()
    foreach(output IN LISTS outputs)
        package_listing("${output}" ${digest} EXPORTS ${library_EXPORTS} PACKAGES ${folders} FROM ${library_FROM} DEPENDS ${presets} INCLUDES "${includes}")
    endforeach()
    add_custom_target(${target}_listing ALL DEPENDS "${built}/${target}.json" SOURCES "${built}/${target}.json")
    add_dependencies(${target} ${target}_listing)
    include(GNUInstallDirs)
    install(FILES "${built}/${target}.json" DESTINATION "${CMAKE_INSTALL_DATADIR}/${target}")
endfunction()
