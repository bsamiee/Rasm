project(rasm-imaging VERSION 0.1.0 DESCRIPTION "Grade, filter, composite, warp and measure pictures with Metal kernels, and give them the look of film, print, paint or video" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

if(APPLE)
    set_source_files_properties(pixel_format.h PROPERTIES LANGUAGE OBJC)
    add_library(${PROJECT_NAME} STATIC pixel_format.m)
    target_frameworks(${PROJECT_NAME} PRIVATE Metal Foundation)
else()
    add_library(${PROJECT_NAME} INTERFACE)
endif()
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} INTERFACE ${package_dependencies})
