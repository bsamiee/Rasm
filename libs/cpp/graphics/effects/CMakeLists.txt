project(rasm-effects-layouts VERSION 0.1.0 DESCRIPTION "Dual C23/MSL effect, transition, and luma shader layouts" LANGUAGES C)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-effects-layouts INTERFACE)
set(package_dependencies rasm-shading)
target_link_libraries(rasm-effects-layouts INTERFACE ${package_dependencies})
target_compile_features(rasm-effects-layouts INTERFACE c_std_23)
target_compile_options(rasm-effects-layouts INTERFACE "$<$<COMPILE_LANGUAGE:Swift>:SHELL:-Xcc -std=c23>")
target_sources(
    rasm-effects-layouts
    INTERFACE
        FILE_SET HEADERS
            BASE_DIRS ../..
            FILES background.h blur.h color.h coverage.h finishing.h glass.h interface.h light.h material.h media.h particles.h procedural.h transitions.h viewport.h visualization.h warp.h
        FILE_SET msl_headers
            TYPE HEADERS
            BASE_DIRS ../..
            FILES
                color_match.h
                enhancement.h
                finishing_operations.h
                image_pair.h
                lighting.h
                reprojection.h
                surface.h
                viewport_operations.h
                materials/aggregate.h
                materials/concrete.h
                materials/fibers.h
                materials/field.h
                materials/grains.h
                materials/masonry.h
                materials/metals.h
                materials/patterns.h
                materials/profiles.h
                materials/stone.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap EffectsLayout.apinotes
)
