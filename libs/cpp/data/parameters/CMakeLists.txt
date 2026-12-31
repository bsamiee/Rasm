project(rasm-parameters VERSION 0.1.0 DESCRIPTION "State the unit, range and meaning of each member of a C record, and list them for the programs that edit it")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(listing/listing.cmake)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB generator CONFIGURE_DEPENDS "listing/*")
add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
target_sources(${PROJECT_NAME} INTERFACE FILE_SET listing TYPE SOURCES BASE_DIRS "${native_include_root}" FILES ${generator})
