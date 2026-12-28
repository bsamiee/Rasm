include("${CMAKE_CURRENT_LIST_DIR}/../../emulation/lower.cmake")
set(listing_script "${CMAKE_CURRENT_LIST_DIR}/listing.sh")

# --- [OPERATIONS] -----------------------------------------------------------------------

function(package_listing output)
    set(program "${CMAKE_CURRENT_FUNCTION_LIST_DIR}")
    get_filename_component(include "${program}/../../.." ABSOLUTE)
    cmake_parse_arguments(PARSE_ARGV 1 listing "" "INTERFACE_DIGEST;DIGEST" "EXPORTS;PACKAGES;FROM")
    set(patterns "")
    set(extensions "")
    foreach(package IN LISTS listing_PACKAGES listing_FROM)
        cmake_path(ABSOLUTE_PATH package BASE_DIRECTORY "${include}")
        list(APPEND patterns "${package}/*.h" "${package}/*.json")
        list(APPEND extensions "${package}/listing.jq")
    endforeach()
    file(GLOB_RECURSE sources CONFIGURE_DEPENDS ${patterns})
    file(GLOB filters CONFIGURE_DEPENDS "${program}/*" ${extensions})
    list(JOIN listing_PACKAGES ":" packages)
    string(REPLACE "${include}/" "" packages "${packages}")
    list(JOIN listing_EXPORTS " " exports)
    add_custom_command(
        OUTPUT "${output}"
        COMMAND
            "${CMAKE_COMMAND}" -E env "INTERFACE_DIGEST=${listing_INTERFACE_DIGEST}" "LISTING_DIGEST=${listing_DIGEST}" "LISTING_EXPORTS=${exports}" "LISTING_DEPFILE=${output}.d" "${script_shell}"
            "${program}/listing.sh" "${output}" "${include}" "${packages}" ${listing_FROM}
        DEPENDS ${sources} ${filters} ${listing_INTERFACE_DIGEST} ${listing_DIGEST}
        DEPFILE "${output}.d"
        CODEGEN
        VERBATIM
    )
endfunction()

function(target_listing target)
    cmake_parse_arguments(PARSE_ARGV 1 library "" "" "EXPORTS;PACKAGES;FROM")
    set(folders "")
    foreach(package IN LISTS library_PACKAGES)
        get_property(folder TARGET ${package} PROPERTY SOURCE_DIR)
        list(APPEND folders "${folder}")
    endforeach()
    list(REMOVE_DUPLICATES folders)
    interface_digest(${target})
    set(listing "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${target}.json")
    package_listing("${listing}" INTERFACE_DIGEST "${interface_digest}" DIGEST "${interface_digest}" EXPORTS ${library_EXPORTS} PACKAGES ${folders} FROM ${library_FROM})
    add_custom_target(${target}_listing ALL DEPENDS "${listing}" SOURCES "${listing}")
    add_dependencies(${target} ${target}_listing)
    install(FILES "${listing}" DESTINATION "${CMAKE_INSTALL_DATADIR}/${target}")
endfunction()

function(target_presets target)
    set(include "${CMAKE_CURRENT_BINARY_DIR}/${target}/presets")
    set(headers "")
    foreach(package IN LISTS ARGN)
        set(header "${include}/${package}/presets.h")
        package_listing("${header}" PACKAGES "${package}" FROM graphics/shading)
        list(APPEND headers "${header}")
    endforeach()
    target_sources(${target} PRIVATE FILE_SET presets TYPE HEADERS BASE_DIRS "${include}" FILES ${headers})
endfunction()

function(target_limits target)
    foreach(package IN LISTS ARGN)
        set(source "${CMAKE_CURRENT_BINARY_DIR}/${target}/limits/${package}/limits.cpp")
        package_listing("${source}" PACKAGES "${package}")
        set_source_files_properties("${source}" PROPERTIES SKIP_LINTING ON)
        target_sources(${target} PRIVATE "${source}")
    endforeach()
endfunction()
