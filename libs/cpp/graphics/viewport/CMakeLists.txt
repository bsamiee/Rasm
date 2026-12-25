if(APPLE)
    project(rasm-viewport-shaders VERSION 0.1.0 DESCRIPTION "Metal kernels that keep and reproject what a viewport drew before" LANGUAGES C)
else()
    project(rasm-viewport-shaders DESCRIPTION "Metal kernels that keep and reproject what a viewport drew before" LANGUAGES C)
endif()

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-imaging-shaders rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-viewport-shaders INTERFACE)
target_sources(
    rasm-viewport-shaders
    INTERFACE
        FILE_SET HEADERS BASE_DIRS ../.. FILES reconstruction/history.h
        FILE_SET kernels TYPE SOURCES BASE_DIRS ../.. FILES reconstruction/history.metal
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap ViewportLayout.apinotes
)
target_link_libraries(rasm-viewport-shaders INTERFACE ${package_dependencies})
