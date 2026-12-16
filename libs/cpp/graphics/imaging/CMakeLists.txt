project(rasm-imaging-shaders VERSION 0.1.0 DESCRIPTION "Metal imaging layouts, pixel storage, compute kernels, and stitchable shaders" LANGUAGES C)

# --- [TARGETS] --------------------------------------------------------------------------

if(CMAKE_SYSTEM_NAME STREQUAL "Darwin")
    enable_language(OBJC)
    find_library(metal_framework Metal NO_CACHE REQUIRED)
    find_library(foundation_framework Foundation NO_CACHE REQUIRED)
    add_library(rasm-imaging-shaders STATIC pixel_format.m)
    target_link_libraries(rasm-imaging-shaders PRIVATE "${metal_framework}" "${foundation_framework}")
else()
    add_library(rasm-imaging-shaders INTERFACE)
endif()
set(package_dependencies rasm-effects-layouts)
target_link_libraries(rasm-imaging-shaders INTERFACE ${package_dependencies})
file(GLOB_RECURSE layouts CONFIGURE_DEPENDS "*.h")
file(GLOB_RECURSE kernels CONFIGURE_DEPENDS "*.metal")
target_sources(
    rasm-imaging-shaders
    INTERFACE
        FILE_SET HEADERS BASE_DIRS ../.. FILES ${layouts}
        FILE_SET kernels TYPE SOURCES BASE_DIRS ../.. FILES ${kernels}
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap ImagingLayout.apinotes
)
