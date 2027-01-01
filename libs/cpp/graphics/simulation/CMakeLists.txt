project(rasm-simulation VERSION 0.1.0 DESCRIPTION "Solve and draw fluids, fire, waves and particles on the GPU in short command buffers, through a C23 interface")

# --- [DEPENDENCIES] ---------------------------------------------------------------------

find_package(blosc CONFIG REQUIRED GLOBAL)
find_package(OpenVDB CONFIG REQUIRED GLOBAL)

include(metallib)

# --- [TARGETS] --------------------------------------------------------------------------

file(GLOB_RECURSE units CONFIGURE_DEPENDS "*.cpp" "*.mm")
add_library(${PROJECT_NAME} SHARED ${units})
target_interface(${PROJECT_NAME})
target_sources(${PROJECT_NAME} PUBLIC FILE_SET HEADERS FILES "${native_include_root}/graphics/scheduling/placement.h")
target_limits(${PROJECT_NAME})
target_link_libraries(
    ${PROJECT_NAME}
    PRIVATE OpenVDB::openvdb blosc_static rasm-effects rasm-imaging rasm-outcomes rasm-parameters rasm-scheduling rasm-shading
)
target_exports(${PROJECT_NAME} simulation_ scheduling_placement_heap)
target_frameworks(${PROJECT_NAME} PRIVATE Foundation Metal)
target_metal_archive(${PROJECT_NAME} ${PROJECT_NAME}-tests)
target_metallib(${PROJECT_NAME} KERNELS ${PROJECT_NAME} rasm-scheduling-abi SOURCES ../imaging/potentials/multigrid.metal INCLUDE_TARGETS rasm-imaging)
target_listing(${PROJECT_NAME} FROM graphics/effects graphics/shading graphics/scheduling/placement.h)
