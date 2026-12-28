project(rasm-imaging VERSION 0.1.0 DESCRIPTION "Grade, filter, composite, warp and measure pictures with Metal kernels, and give them the look of film, print, paint or video")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE plans CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${plans})
if(APPLE)
    set_source_files_properties(pixel_format.h PROPERTIES LANGUAGE OBJC)
    target_sources(${PROJECT_NAME} PRIVATE pixel_format.m)
    target_frameworks(${PROJECT_NAME} PRIVATE Metal Foundation)
endif()
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME} graphics/imaging)
target_presets(${PROJECT_NAME} graphics/imaging)
target_sources(
    ${PROJECT_NAME}
    PUBLIC FILE_SET HEADERS FILES analysis/pyramids.hpp analysis/scores.hpp filters/distance_transform.hpp filters/downsampling.hpp potentials/multigrid.hpp
)
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-scheduling-abi rasm-shading PRIVATE rasm-outcomes)
