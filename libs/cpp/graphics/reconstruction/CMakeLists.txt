if(APPLE)
    project(rasm-reconstruction VERSION 0.1.0 DESCRIPTION "Kernels and MetalFX bindings that rebuild a clean view from noisy frames and their history" LANGUAGES C)
else()
    project(rasm-reconstruction DESCRIPTION "Kernels that rebuild a clean view from noisy frames and their history" LANGUAGES C)
endif()

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} INTERFACE)
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} INTERFACE ${package_dependencies})
if(APPLE)
    target_sources(${PROJECT_NAME} INTERFACE FILE_SET metalfx_headers TYPE HEADERS BASE_DIRS ../.. FILES denoised_scaling.hpp)
    set_source_files_properties(denoised_scaling.hpp PROPERTIES LANGUAGE OBJCXX)
    target_frameworks(${PROJECT_NAME} INTERFACE MetalFX)
endif()
