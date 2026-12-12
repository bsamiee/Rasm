project(rasm-shading VERSION 0.1.0 DESCRIPTION "Dual C23/MSL shading primitives, fields, noise, and optical helpers" LANGUAGES C)

# --- [TARGETS] --------------------------------------------------------------------------

add_library(rasm-shading INTERFACE)
target_sources(
    rasm-shading
    INTERFACE FILE_SET HEADERS BASE_DIRS ../.. FILES aperture.h distortion.h fields.h gradient_noise.h hash.h noise.h primitives.h projections.h sampling.h
)
target_sources(
    rasm-shading
    INTERFACE FILE_SET msl_headers TYPE HEADERS BASE_DIRS ../.. FILES blend.h color.h filter.h finishing.h optics.h perceptual.h
)
target_sources(rasm-shading INTERFACE FILE_SET clang_module TYPE HEADERS BASE_DIRS ../.. FILES module.modulemap ShadingLayout.apinotes)

install(TARGETS rasm-shading COMPONENT Development FILE_SET HEADERS FILE_SET msl_headers FILE_SET clang_module)
