if(APPLE)
    project(rasm-imaging-shaders VERSION 0.1.0 DESCRIPTION "Metal imaging layouts, pixel storage, compute kernels, and stitchable shaders" LANGUAGES C)
else()
    project(rasm-imaging-shaders DESCRIPTION "Metal imaging layouts, pixel storage, compute kernels, and stitchable shaders" LANGUAGES C)
endif()

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

if(APPLE)
    set_source_files_properties(pixel_format.h PROPERTIES LANGUAGE OBJC)
    add_library(rasm-imaging-shaders STATIC pixel_format.m)
    target_frameworks(rasm-imaging-shaders PRIVATE Metal Foundation)
else()
    add_library(rasm-imaging-shaders INTERFACE)
endif()
target_interface(rasm-imaging-shaders)
target_link_libraries(rasm-imaging-shaders INTERFACE ${package_dependencies})
