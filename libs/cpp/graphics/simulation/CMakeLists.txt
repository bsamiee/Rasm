project(rasm-simulation VERSION 0.1.0 DESCRIPTION "Solve and draw fluids, fire, waves and particles on the GPU in short command buffers, through a C23 interface")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

include(metallib)

# --- [PATHS] ----------------------------------------------------------------------------

file(GLOB_RECURSE implementations CONFIGURE_DEPENDS "*.cpp" "*.mm")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(${PROJECT_NAME} SHARED ${implementations})
target_interface(${PROJECT_NAME})
target_limits(${PROJECT_NAME} graphics/simulation)
target_link_libraries(${PROJECT_NAME} PRIVATE rasm-effects rasm-imaging rasm-outcomes rasm-scheduling)
target_exports(${PROJECT_NAME} simulation_)
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)

# --- [SHADERS]

get_target_property(kernels ${PROJECT_NAME} SOURCE_SET_kernels)
get_target_property(ordering rasm-scheduling-abi SOURCE_SET_kernels)
get_target_property(multigrid rasm-imaging SOURCE_SET_kernels)
list(FILTER multigrid INCLUDE REGEX "/potentials/multigrid[.]metal$")
target_metallib(${PROJECT_NAME} SOURCES ${kernels} ${ordering} ${multigrid} INCLUDE_TARGETS ${PROJECT_NAME} rasm-effects)

# --- [LISTING]

target_listing(${PROJECT_NAME} graphics/simulation EXPORTS simulation_ FROM graphics/effects)
