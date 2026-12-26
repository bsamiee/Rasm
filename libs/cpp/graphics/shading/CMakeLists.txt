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
                accumulation.h
                aperture.h
                blend.h
                color.h
                distortion.h
                fiber.h
                fields.h
                geometry.h
                gradient_noise.h
                grid.h
                hash.h
                lights.h
                lines.h
                measured_colors.h
                medium.h
                motion_blur.h
                neural_network.h
                neural_texture.h
                noise.h
                optics.h
                parameter.h
                pigment.h
                primitives.h
                projections.h
                random/draws.h
                sampling.h
                scatter.h
                spectra.h
                stars.h
                substances.h
                surface_properties.h
                transport.h
                varying.h
                visibility.h
        FILE_SET msl_headers
            TYPE HEADERS
            BASE_DIRS ../..
            FILES
                cells.h
                diffuse.h
                discs.h
                distance_transform.h
                dual.h
                filter.h
                filtered_fields.h
                instantiation.h
                microfacet.h
                microflake.h
                numerics/bessel.h
                numerics/fourier.h
                numerics/iteration.h
                numerics/morton.h
                numerics/rational.h
                numerics/reduction.h
                numerics/reservation.h
                perceptual.h
                random/sequences.h
                strewing.h
                surface_layers.h
                surface_location.h
        FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap ShadingLayout.apinotes
)
