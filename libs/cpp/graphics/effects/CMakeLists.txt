project(rasm-effects-layouts VERSION 0.1.0 DESCRIPTION "Dual C23/MSL effect, transition, luma, and theme shader layouts" LANGUAGES C)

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
            FILES
                background.h
                blur.h
                color.h
                coverage.h
                effects.h
                finishing.h
                glass.h
                interface.h
                light.h
                luma.h
                material.h
                media.h
                particles.h
                procedural.h
                theme.h
                transitions.h
                viewport.h
                visualization.h
                warp.h
        FILE_SET msl_headers TYPE HEADERS BASE_DIRS ../.. FILES pair.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap EffectsLayout.apinotes
)
