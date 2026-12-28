project(rasm-simulation VERSION 0.1.0 DESCRIPTION "Fluid, fire, wave, and particle solvers behind a C interface that divides its work into short command buffers" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")

# --- [PATHS] ----------------------------------------------------------------------------

file(GLOB_RECURSE implementations CONFIGURE_DEPENDS "*.mm")
get_target_property(drawn rasm-effects-layouts SOURCE_SET_kernels)
list(FILTER drawn INCLUDE REGEX "/environment/(clouds|sky|volumes)\\.metal$")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED ${implementations})
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-effects-layouts rasm-scheduling-pace PRIVATE rasm-scheduling)
target_exports(${PROJECT_NAME} simulation_)
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)

# --- [SHADERS]

get_target_property(kernels ${PROJECT_NAME} SOURCE_SET_kernels)
target_metallib(${PROJECT_NAME} SOURCES ${kernels} ${drawn} INCLUDE_TARGETS ${PROJECT_NAME} rasm-effects-layouts)
