project(rasm-shading VERSION 0.1.0 DESCRIPTION "Compute light, color, fields, noise, sampling and geometry with one set of functions in C and in Metal shaders")

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.cpp")
add_library(${PROJECT_NAME} STATIC ${units})
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-outcomes)

# --- [INSTALL] --------------------------------------------------------------------------

install(DIRECTORY listing DESTINATION "${CMAKE_INSTALL_DATADIR}/${PROJECT_NAME}" USE_SOURCE_PERMISSIONS)
