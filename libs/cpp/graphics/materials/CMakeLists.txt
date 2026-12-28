project(
    rasm-materials
    VERSION 0.1.0
    DESCRIPTION "Form procedural materials from stages, then bake them to textures or sample them at points on the GPU, through a C23 interface"
    LANGUAGES C CXX OBJCXX
)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies glaze magic_enum utf8proc)
find_package(glaze CONFIG REQUIRED GLOBAL)
find_package(magic_enum CONFIG REQUIRED GLOBAL)
find_package(utf8proc CONFIG REQUIRED GLOBAL)
include(metallib)
include(GNUInstallDirs)
include(listing.cmake)

# --- [PATHS] ----------------------------------------------------------------------------

file(GLOB implementations CONFIGURE_DEPENDS "*.cpp" "*.mm" "baking/*.mm" "layouts/*.cpp")
get_target_property(relief rasm-imaging SOURCE_SET_kernels)
list(FILTER relief INCLUDE REGEX "/relief/(erosion|heights|outlines|regions|sky_view|transport)\\.metal$")
get_target_property(preparation rasm-shading SOURCE_SET_kernels)
list(FILTER preparation INCLUDE REGEX "/fields/preparation\\.metal$")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED ${implementations})
target_interface(${PROJECT_NAME})
target_sources(${PROJECT_NAME} INTERFACE FILE_SET documents TYPE SOURCES BASE_DIRS ../.. FILES ${listing_documents} listing.jq)
target_link_libraries(
    ${PROJECT_NAME}
    PUBLIC rasm-imaging rasm-meshes rasm-scheduling-abi rasm-shading rasm-vector rasm-viewport
    PRIVATE glaze::glaze magic_enum::magic_enum rasm-outcomes rasm-reconstruction-frames rasm-scheduling utf8proc::utf8proc
)
target_exports(${PROJECT_NAME} material_)
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)

# --- [SHADERS]

get_target_property(kernels ${PROJECT_NAME} SOURCE_SET_kernels)
material_stages(stages ${kernels})
target_metallib(
    ${PROJECT_NAME}
    LISTING material_listing
    INTERFACE interface.h ${stages}
    SOURCES ${kernels} ${relief} ${preparation}
    INCLUDE_TARGETS ${PROJECT_NAME} rasm-imaging rasm-viewport
    OPTIONS -mllvm -inline-threshold=1000000
)

# --- [INSTALL] --------------------------------------------------------------------------

install(FILES "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}/${PROJECT_NAME}.json" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
