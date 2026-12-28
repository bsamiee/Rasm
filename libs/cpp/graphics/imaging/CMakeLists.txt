if(APPLE)
    project(rasm-imaging-shaders VERSION 0.1.0 DESCRIPTION "Metal imaging layouts, pixel storage, compute kernels, and stitchable shaders" LANGUAGES C)
else()
    project(rasm-imaging-shaders DESCRIPTION "Metal imaging layouts, pixel storage, compute kernels, and stitchable shaders" LANGUAGES C)
endif()

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)
file(GLOB layouts CONFIGURE_DEPENDS "*/*.h")
list(FILTER layouts EXCLUDE REGEX "/structure_tensor\\.h$")
file(GLOB_RECURSE kernels CONFIGURE_DEPENDS "*.metal")

# --- [TARGETS] --------------------------------------------------------------------------

if(APPLE)
    list(APPEND layouts pixel_format.h)
    set_source_files_properties(pixel_format.h PROPERTIES LANGUAGE OBJC)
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
        FILE_SET msl_headers TYPE HEADERS BASE_DIRS ../.. FILES analysis/structure_tensor.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap ImagingLayout.apinotes
)
target_link_libraries(rasm-imaging-shaders INTERFACE ${package_dependencies})
