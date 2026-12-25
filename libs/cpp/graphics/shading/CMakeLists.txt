project(rasm-shading VERSION 0.1.0 DESCRIPTION "Dual C23/MSL shading primitives, fields, noise, and optical helpers" LANGUAGES C)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-shading INTERFACE)
target_compile_features(rasm-shading INTERFACE c_std_23)
target_compile_options(rasm-shading INTERFACE "$<$<COMPILE_LANGUAGE:Swift>:SHELL:-Xcc -std=c2y>")
target_sources(
    rasm-shading
    INTERFACE
        FILE_SET HEADERS
            BASE_DIRS ../..
            FILES
                aperture.h
                brdf.h
                color.h
                distortion.h
                fields.h
                flow.h
                geometry.h
                gradient_noise.h
                hash.h
                lines.h
                medium.h
                noise.h
                optics.h
                parameter.h
                primitives.h
                projections.h
                sampling.h
                scatter.h
                stars.h
                surface_properties.h
                varying.h
        FILE_SET msl_headers TYPE HEADERS BASE_DIRS ../.. FILES blend.h distance_transform.h dual.h filter.h instantiation.h perceptual.h voronoi.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap ShadingLayout.apinotes
)
