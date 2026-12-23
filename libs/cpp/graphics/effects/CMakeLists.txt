project(rasm-effects-layouts VERSION 0.1.0 DESCRIPTION "Dual C23/MSL effect, transition, and luma shader layouts" LANGUAGES C)

# --- [DEPENDENCIES] ---------------------------------------------------------------------

set(package_dependencies rasm-shading)
cmake_path(GET CMAKE_CURRENT_SOURCE_DIR PARENT_PATH graphics)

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
                finishing.h
                glass.h
                ground_cover.h
                interface.h
                light.h
                material.h
                media.h
                ocean.h
                particles.h
                procedural.h
                transitions.h
                viewport.h
                visualization.h
                warp.h
        FILE_SET shared_layouts
            TYPE HEADERS
            BASE_DIRS ../..
            FILES
                ${graphics}/imaging/color/luts.h
                ${graphics}/imaging/color/transfers.h
                ${graphics}/imaging/finish/film.h
                ${graphics}/imaging/finish/television.h
                ${graphics}/imaging/optics/flares.h
                ${graphics}/imaging/procedural/patterns.h
                ${graphics}/imaging/procedural/shapes.h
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
                transition_folds.h
                transition_motion.h
                transition_wipes.h
                viewport_operations.h
                ../materials/aggregate.h
                ../materials/ceramics.h
                ../materials/concrete.h
                ../materials/fabric.h
                ../materials/field.h
                ../materials/flakes.h
                ../materials/footprint.h
                ../materials/formwork.h
                ../materials/grains.h
                ../materials/joints.h
                ../materials/liquid_metal.h
                ../materials/machining.h
                ../materials/masonry.h
                ../materials/paper.h
                ../materials/particles.h
                ../materials/patterns.h
                ../materials/profiles.h
                ../materials/stone.h
                ../materials/timber.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap EffectsLayout.apinotes
)
target_link_libraries(rasm-effects-layouts INTERFACE ${package_dependencies})
