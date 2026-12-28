get_filename_component(listing_include "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
set(listing_script "${CMAKE_CURRENT_LIST_DIR}/listing.sh")
set(listing_template "${CMAKE_CURRENT_LIST_DIR}/listing.c.in")
file(GLOB listing_filters CONFIGURE_DEPENDS "${CMAKE_CURRENT_LIST_DIR}/*.jq")
file(GLOB_RECURSE listing_documents CONFIGURE_DEPENDS "${CMAKE_CURRENT_LIST_DIR}/*.json")
file(
    GLOB_RECURSE listing_records
    CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_LIST_DIR}/*.h"
    "${CMAKE_CURRENT_LIST_DIR}/../imaging/relief/*.h"
    "${CMAKE_CURRENT_LIST_DIR}/../scheduling/pace.h"
    "${CMAKE_CURRENT_LIST_DIR}/../shading/*.h"
)

# --- [OPERATIONS] -----------------------------------------------------------------------

function(material_stages units)
    set(found "")
    foreach(unit IN LISTS ARGN)
        file(STRINGS "${unit}" declarations REGEX "^MATERIAL_(FIELD_STAGE|STAGE|JOIN|WEAR|BREAK)\\(" LIMIT_COUNT 1)
        if(declarations)
            list(APPEND found "${unit}")
        endif()
    endforeach()
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${ARGN})
    set(${units} "${found}" PARENT_SCOPE)
endfunction()

function(material_listing output interface digest)
    set(sources ${ARGN})
    list(TRANSFORM sources REPLACE "^([^/].*)$" "${CMAKE_CURRENT_SOURCE_DIR}/\\1")
    list(TRANSFORM sources REPLACE "[^/]+$" "*.json" OUTPUT_VARIABLE documents)
    list(REMOVE_DUPLICATES documents)
    file(GLOB documents CONFIGURE_DEPENDS ${documents})
    add_custom_command(
        OUTPUT "${output}"
        COMMAND "${CMAKE_COMMAND}" -E env "INTERFACE_DIGEST=${interface}" "LISTING_DIGEST=${digest}" "${listing_script}" "${output}" "${listing_include}" ${sources}
        DEPENDS ${sources} ${listing_records} ${listing_documents} ${documents} ${interface} ${digest} "${listing_script}" "${listing_template}" ${listing_filters}
        CODEGEN
        VERBATIM
    )
endfunction()
