project(rasm-imaging-shaders VERSION 0.1.0 DESCRIPTION "Metal imaging layouts, pixel storage, compute kernels, and stitchable shaders" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)
file(GLOB_RECURSE layouts CONFIGURE_DEPENDS "*.h")
if(TARGET rasm-effects-layouts)
    list(APPEND package_dependencies rasm-effects-layouts)
    get_property(shared TARGET rasm-effects-layouts PROPERTY HEADER_SET_shared_layouts)
    list(REMOVE_ITEM layouts ${shared})
endif()
list(REMOVE_ITEM layouts "${CMAKE_CURRENT_SOURCE_DIR}/grid.h")
file(GLOB_RECURSE kernels CONFIGURE_DEPENDS "*.metal")

# --- [TARGETS] --------------------------------------------------------------------------

if(CMAKE_SYSTEM_NAME STREQUAL "Darwin")
    add_library(rasm-imaging-shaders STATIC pixel_format.m)
    target_frameworks(rasm-imaging-shaders PRIVATE Metal Foundation)
else()
    add_library(rasm-imaging-shaders INTERFACE)
endif()
target_sources(
    rasm-imaging-shaders
    INTERFACE
        FILE_SET HEADERS BASE_DIRS ../.. FILES ${layouts}
        FILE_SET kernels TYPE SOURCES BASE_DIRS ../.. FILES ${kernels}
        FILE_SET msl_headers TYPE HEADERS BASE_DIRS ../.. FILES grid.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap ImagingLayout.apinotes
)
target_link_libraries(rasm-imaging-shaders INTERFACE ${package_dependencies})
