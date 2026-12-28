project(rasm-simulation VERSION 0.1.0 DESCRIPTION "Solve and draw fluids, fire, waves and particles on the GPU in short command buffers, through a C23 interface" LANGUAGES C OBJCXX)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include("${CMAKE_SOURCE_DIR}/.config/cmake/metallib.cmake")

# --- [PATHS] ----------------------------------------------------------------------------

file(GLOB_RECURSE implementations CONFIGURE_DEPENDS "*.mm")
get_target_property(drawn rasm-effects SOURCE_SET_kernels)
list(FILTER drawn INCLUDE REGEX "/environment/(clouds|sky|volumes)\\.metal$")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED ${implementations})
target_interface(${PROJECT_NAME})
target_link_libraries(${PROJECT_NAME} PUBLIC rasm-effects rasm-scheduling-abi PRIVATE rasm-scheduling)
target_exports(${PROJECT_NAME} simulation_)
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)

# --- [SHADERS]

get_target_property(kernels ${PROJECT_NAME} SOURCE_SET_kernels)
target_metallib(${PROJECT_NAME} SOURCES ${kernels} ${drawn} INCLUDE_TARGETS ${PROJECT_NAME} rasm-effects)
