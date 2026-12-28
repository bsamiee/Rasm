project(rasm-shading VERSION 0.1.0 DESCRIPTION "Compute light, color, fields, noise, sampling and geometry with one set of functions in C and in Metal shaders")
include(listing/listing.cmake)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.cpp")
file(GLOB generator CONFIGURE_DEPENDS "listing/*")
add_library(${PROJECT_NAME} STATIC ${units})
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME} graphics/shading)
target_presets(${PROJECT_NAME} graphics/shading)
target_sources(${PROJECT_NAME} PUBLIC FILE_SET HEADERS FILES fields/members.hpp limits.hpp vectors.hpp)
target_sources(${PROJECT_NAME} INTERFACE FILE_SET listing TYPE SOURCES BASE_DIRS ../.. FILES ${generator})
target_link_libraries(${PROJECT_NAME} PRIVATE "$<BUILD_LOCAL_INTERFACE:rasm-outcomes>")

# --- [INSTALL] --------------------------------------------------------------------------

set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/.config/metal.cfg")
file(READ "${CMAKE_SOURCE_DIR}/.config/metal.cfg" flags)
string(REGEX REPLACE "\n# --- \\[WARNINGS\\].*" "" flags "${flags}")
file(CONFIGURE OUTPUT metal.cfg CONTENT "${flags}" @ONLY)
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/metal.cfg" DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}")
