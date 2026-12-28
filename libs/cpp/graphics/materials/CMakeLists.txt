project(rasm-material-shaders VERSION 0.1.0 DESCRIPTION "Stages that form procedural materials, baked on the GPU through a C23 interface" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")
include(GNUInstallDirs)
include(listing.cmake)

# --- [PATHS] ----------------------------------------------------------------------------

file(GLOB private_headers CONFIGURE_DEPENDS "*.hpp")
file(GLOB implementations CONFIGURE_DEPENDS "*.mm")
get_target_property(relief rasm-imaging-shaders SOURCE_SET_kernels)
list(FILTER relief INCLUDE REGEX "/relief/(conversion|exposure|padding|profiles|regions|transport|weathering)\\.metal$")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED ${implementations})
target_interface(${PROJECT_NAME})
target_sources(
    ${PROJECT_NAME}
    INTERFACE FILE_SET documents TYPE SOURCES BASE_DIRS ../.. FILES ${listing_documents}
    PRIVATE FILE_SET private_headers TYPE HEADERS BASE_DIRS ../.. FILES ${private_headers}
)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-imaging-shaders rasm-scheduling-pace rasm-shading rasm-vector-shaders PRIVATE rasm-reconstruction rasm-scheduling)
target_link_options(${PROJECT_NAME} PRIVATE "LINKER:-exported_symbol,_material_*")
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal MetalFX)

# --- [SHADERS]

get_target_property(kernels ${PROJECT_NAME} SOURCE_SET_kernels)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${kernels})
set(published materials.h preview.h)
foreach(unit IN LISTS kernels)
    file(STRINGS "${unit}" declarations REGEX "^MATERIAL_(FIELD_STAGE|STAGE|JOIN)\\(" LIMIT_COUNT 1)
    if(declarations)
        list(APPEND published "${unit}")
    endif()
endforeach()
target_metallib(
    ${PROJECT_NAME}
    LISTING material_listing
    INTERFACE ${published}
    SOURCES ${kernels} ${relief}
    INCLUDE_TARGETS ${PROJECT_NAME} rasm-imaging-shaders
    OPTIONS -mllvm -inline-threshold=1000000
)

# --- [INSTALL] --------------------------------------------------------------------------

install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}.metallib" "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}.json" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
install(PROGRAMS "${listing_script}" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
install(FILES "${listing_template}" ${listing_filters} DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
