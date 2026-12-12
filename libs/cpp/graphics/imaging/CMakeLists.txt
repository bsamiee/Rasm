project(rasm-imaging-shaders VERSION 0.1.0 DESCRIPTION "Metal 4.1 imaging compute and stitchable shader headers" LANGUAGES C)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-imaging-shaders INTERFACE)
target_link_libraries(rasm-imaging-shaders INTERFACE rasm-shading)
target_sources(
    rasm-imaging-shaders
    INTERFACE
        FILE_SET HEADERS
            BASE_DIRS ../..
            FILES
                analysis/sorting.h
                analysis/statistics.h
                analysis/studio_lighting.h
                analysis/world_position.h
                color/aces.h
                color/channels.h
                color/composite.h
                color/gamuts.h
                color/grading.h
                color/luts.h
                color/matte.h
                color/tone.h
                color/transfers.h
                finish/dither.h
                finish/film.h
                finish/glitch.h
                finish/grain.h
                finish/television.h
                finish/video.h
                optics/bloom.h
                optics/bokeh.h
                optics/bokeh_depth.h
                optics/convolution.h
                optics/diffraction.h
                optics/edge_sources.h
                optics/edges.h
                optics/flares.h
                optics/kuwahara.h
                optics/maps.h
                optics/moments.h
                optics/outlines.h
                optics/sharpen.h
                optics/tone.h
                optics/vignette.h
                procedural/atmosphere.h
                procedural/cells.h
                procedural/particles.h
                procedural/patterns.h
                procedural/shapes.h
                procedural/textures.h
                present/guides.h
                present/present.h
)
target_sources(rasm-imaging-shaders INTERFACE FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap ImagingLayout.apinotes)

install(TARGETS rasm-imaging-shaders COMPONENT Development FILE_SET HEADERS FILE_SET clang_module)
