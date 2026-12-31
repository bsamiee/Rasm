project(rasm-shading VERSION 0.1.0 DESCRIPTION "Compute light, color, fields, noise, sampling and geometry with one set of functions in C and in Metal shaders")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${units})
if(APPLE)
    set_source_files_properties(pixel_format.h PROPERTIES LANGUAGE OBJC)
    target_sources(${PROJECT_NAME} PRIVATE pixel_format.m)
    target_frameworks(${PROJECT_NAME} PRIVATE Metal Foundation)
endif()
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-parameters)
target_limits(${PROJECT_NAME})
target_presets(${PROJECT_NAME})
target_sources(
    ${PROJECT_NAME}
    PUBLIC FILE_SET HEADERS FILES fields/members.hxx fields/strokes.hxx fields/visits.hxx limits.hxx vectors.hxx
)
target_link_libraries(${PROJECT_NAME} PRIVATE "$<BUILD_LOCAL_INTERFACE:rasm-outcomes>")

# --- [INSTALL] --------------------------------------------------------------------------

set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/.config/metal.cfg")
file(READ "${CMAKE_SOURCE_DIR}/.config/metal.cfg" flags)
string(REGEX REPLACE "\n# --- \\[WARNINGS\\].*" "" flags "${flags}")
file(CONFIGURE OUTPUT metal.cfg CONTENT "${flags}" @ONLY)
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/metal.cfg" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
