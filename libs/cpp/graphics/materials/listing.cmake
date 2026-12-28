include("${CMAKE_CURRENT_LIST_DIR}/../shading/listing/listing.cmake")
file(GLOB_RECURSE listing_documents CONFIGURE_DEPENDS "${CMAKE_CURRENT_LIST_DIR}/*.json")

# --- [OPERATIONS] -----------------------------------------------------------------------

function(material_stages units)
    set(found "")
    foreach(unit IN LISTS ARGN)
        file(STRINGS "${unit}" declarations REGEX "^MATERIAL_(FIELD_STAGE|STAGE|JOIN|LOSS)\\(" LIMIT_COUNT 1)
        if(declarations)
            list(APPEND found "${unit}")
        endif()
    endforeach()
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${ARGN})
    set(${units} "${found}" PARENT_SCOPE)
endfunction()

function(material_listing output interface digest)
    package_listing("${output}" INTERFACE_DIGEST "${interface}" DIGEST "${digest}" PACKAGES "${CMAKE_CURRENT_SOURCE_DIR}" graphics/shading)
endfunction()
