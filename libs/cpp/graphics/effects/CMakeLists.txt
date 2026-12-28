project(rasm-effects-layouts VERSION 0.1.0 DESCRIPTION "Dual C23/MSL effect layouts, MSL operations, and material kernels" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-imaging-shaders rasm-reconstruction rasm-shading)
file(GLOB_RECURSE kernels CONFIGURE_DEPENDS "*.metal")

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-effects-layouts INTERFACE)
target_compile_features(rasm-effects-layouts INTERFACE c_std_23)
target_compile_options(rasm-effects-layouts INTERFACE "$<$<COMPILE_LANGUAGE:Swift>:SHELL:-Xcc -std=c2y>")
target_sources(
    rasm-effects-layouts
    INTERFACE
        FILE_SET HEADERS
            BASE_DIRS ../..
            FILES
                background.h
                blur.h
                color.h
                coverage.h
                environment/stars.h
                environment/clouds.h
                environment/fire.h
                environment/precipitation.h
                environment/sky.h
                environment/volumes.h
                environment/water.h
                glass.h
                ground_cover.h
                illumination.h
                interface.h
                light.h
                material.h
                media.h
                particles.h
                particles/populations.h
                procedural.h
                simulation/atmosphere.h
                simulation/combustion.h
                simulation/domain.h
                simulation/fluids.h
                simulation/neighbor_grid.h
                simulation/ocean.h
                simulation/particles.h
                simulation/compositing.h
                simulation/potential.h
                simulation/pressure.h
                simulation/waves.h
                transitions.h
                viewport.h
                visualization.h
                warp.h
        FILE_SET kernels TYPE SOURCES BASE_DIRS ../.. FILES ${kernels}
        FILE_SET msl_headers
            TYPE HEADERS
            BASE_DIRS ../..
            FILES
                image_pair.h
                marks.h
                transitions/cloth.h
                transitions/fracture.h
                transitions/melt.h
                transitions/motion.h
                transitions/orders.h
                transitions/planes.h
                transitions/sand.h
                viewport_operations.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap EffectsLayout.apinotes
)
target_link_libraries(rasm-effects-layouts INTERFACE ${package_dependencies})
