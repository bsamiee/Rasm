get_filename_component(listing_include "${CMAKE_CURRENT_LIST_DIR}/../../.." ABSOLUTE)
set(listing_program "${CMAKE_CURRENT_LIST_DIR}")
set(listing_script "${listing_program}/listing.sh")

# --- [OPERATIONS] -----------------------------------------------------------------------

function(package_listing output)
    cmake_parse_arguments(PARSE_ARGV 1 listing "" "INTERFACE_DIGEST;DIGEST" "PACKAGES")
    list(TRANSFORM listing_PACKAGES REPLACE "^([^/].*)$" "${listing_include}/\\1")
    list(TRANSFORM listing_PACKAGES APPEND "/*.h" OUTPUT_VARIABLE headers)
    list(TRANSFORM listing_PACKAGES APPEND "/*.json" OUTPUT_VARIABLE documents)
    list(TRANSFORM listing_PACKAGES APPEND "/listing.jq" OUTPUT_VARIABLE extensions)
    file(GLOB_RECURSE sources CONFIGURE_DEPENDS ${headers} ${documents})
    file(GLOB filters CONFIGURE_DEPENDS "${listing_program}/*" ${extensions})
    add_custom_command(
        OUTPUT "${output}"
        COMMAND
            "${CMAKE_COMMAND}" -E env "INTERFACE_DIGEST=${listing_INTERFACE_DIGEST}" "LISTING_DIGEST=${listing_DIGEST}" "LISTING_DEPFILE=${output}.d" "${listing_script}" "${output}"
            "${listing_include}" ${listing_PACKAGES}
        DEPENDS ${sources} ${filters} ${listing_INTERFACE_DIGEST} ${listing_DIGEST}
        DEPFILE "${output}.d"
        CODEGEN
        VERBATIM
    )
endfunction()
