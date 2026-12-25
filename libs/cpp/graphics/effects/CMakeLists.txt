project(rasm-effects-layouts VERSION 0.1.0 DESCRIPTION "Dual C23/MSL effect layouts, MSL operations, and material kernels" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-imaging-shaders rasm-shading)
file(GLOB materials CONFIGURE_DEPENDS "materials/*.h")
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
                atmosphere.h
                background.h
                blur.h
                color.h
                coverage.h
                environment/stars.h
                environment/fire.h
                finishing.h
                glass.h
                ground_cover.h
                illumination.h
                interface.h
                light.h
                material.h
                media.h
                ocean.h
                particles.h
                particles/populations.h
                procedural.h
                simulation/combustion.h
                simulation/domain.h
                simulation/fluids.h
                simulation/neighbor_grid.h
                simulation/particles.h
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
            FILES image_pair.h lighting.h surface.h transitions/cloth.h transitions/matter.h transitions/motion.h transitions/orders.h transitions/planes.h viewport_operations.h ${materials}
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap EffectsLayout.apinotes
)
target_link_libraries(rasm-effects-layouts INTERFACE ${package_dependencies})
