set(listing_script "${CMAKE_CURRENT_LIST_DIR}/listing.sh")

# --- [OPERATIONS] -----------------------------------------------------------------------

function(package_listing output)
    set(program "${CMAKE_CURRENT_FUNCTION_LIST_DIR}")
    get_filename_component(include "${program}/../../.." ABSOLUTE)
    cmake_parse_arguments(PARSE_ARGV 1 listing "" "INTERFACE_DIGEST;DIGEST" "PACKAGES")
    list(TRANSFORM listing_PACKAGES REPLACE "^([^/].*)$" "${include}/\\1")
    list(TRANSFORM listing_PACKAGES APPEND "/*.h" OUTPUT_VARIABLE headers)
    list(TRANSFORM listing_PACKAGES APPEND "/*.json" OUTPUT_VARIABLE documents)
    list(TRANSFORM listing_PACKAGES APPEND "/listing.jq" OUTPUT_VARIABLE extensions)
    file(GLOB_RECURSE sources CONFIGURE_DEPENDS ${headers} ${documents})
    file(GLOB filters CONFIGURE_DEPENDS "${program}/*" ${extensions})
    add_custom_command(
        OUTPUT "${output}"
        COMMAND
            "${CMAKE_COMMAND}" -E env "INTERFACE_DIGEST=${listing_INTERFACE_DIGEST}" "LISTING_DIGEST=${listing_DIGEST}" "LISTING_DEPFILE=${output}.d" "${program}/listing.sh" "${output}" "${include}"
            ${listing_PACKAGES}
        DEPENDS ${sources} ${filters} ${listing_INTERFACE_DIGEST} ${listing_DIGEST}
        DEPFILE "${output}.d"
        CODEGEN
        VERBATIM
    )
endfunction()
