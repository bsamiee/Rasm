#pragma once

#include "data/parameters/parameter.h"

#include "atlas.h"
#include "bake.h"
#include "design.h"
#include "library.h"
#include "sampler.h"
#include "scene.h"
#include "search.h"
#include "spacings.h"
#include "unit_lists.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

#define MATERIAL_OPERATIONS(OPERATION) \
    OPERATION(error_read) \
    OPERATION(error_destroy) \
    OPERATION(library_open) \
    OPERATION(texel_value) \
    OPERATION(library_stages_read) \
    OPERATION(library_chains_read) \
    OPERATION(library_channels_read) \
    OPERATION(library_usage_read) \
    OPERATION(library_destroy) \
    OPERATION(design_read) \
    OPERATION(design_edit) \
    OPERATION(design_lift) \
    OPERATION(design_graph_read) \
    OPERATION(design_text_read) \
    OPERATION(design_weave_read) \
    OPERATION(design_changes_read) \
    OPERATION(design_compile) \
    OPERATION(design_destroy) \
    OPERATION(program_graph_read) \
    OPERATION(program_sample) \
    OPERATION(program_destroy) \
    OPERATION(search_create) \
    OPERATION(search_find) \
    OPERATION(matches_rank) \
    OPERATION(matches_read) \
    OPERATION(matches_destroy) \
    OPERATION(search_destroy) \
    OPERATION(appearance_measure) \
    OPERATION(appearance_compare) \
    OPERATION(program_spacings_read) \
    OPERATION(spacing_fit_read) \
    OPERATION(spacings_across_read) \
    OPERATION(spacings_down_read) \
    OPERATION(spacing_value_read) \
    OPERATION(daylight_read) \
    OPERATION(lamp_response) \
    OPERATION(layers_fold) \
    OPERATION(program_domain_read) \
    OPERATION(program_radii_read) \
    OPERATION(bake_create) \
    OPERATION(bake_cost_read) \
    OPERATION(bake_edit) \
    OPERATION(bake_measure) \
    OPERATION(bake_write) \
    OPERATION(bake_compare) \
    OPERATION(bake_destroy) \
    OPERATION(atlas_create) \
    OPERATION(atlas_domain_read) \
    OPERATION(atlas_destroy) \
    OPERATION(sampler_create) \
    OPERATION(sampler_edit) \
    OPERATION(sampler_write) \
    OPERATION(sampler_stages_read) \
    OPERATION(sampler_destroy) \
    OPERATION(design_units_read) \
    OPERATION(design_starts_read) \
    OPERATION(scene_supported) \
    OPERATION(lighting_create) \
    OPERATION(lighting_edit) \
    OPERATION(lighting_sources_read) \
    OPERATION(lighting_environment_read) \
    OPERATION(lighting_destroy) \
    OPERATION(scene_create) \
    OPERATION(scene_edit) \
    OPERATION(scene_bounds_read) \
    OPERATION(scene_shot_read) \
    OPERATION(scene_render) \
    OPERATION(scene_samples_read) \
    OPERATION(scene_destroy)

#define MATERIAL_MEMBER(name) __typeof__(&material_##name) _Nonnull const name;

typedef struct material_interface {
    MATERIAL_OPERATIONS(MATERIAL_MEMBER)
} material_interface;

#undef MATERIAL_MEMBER

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Operations of this library, read after verifying its interface. Keep the library loaded until every handle it made is destroyed") const material_interface*
material_interface_read(void);

typedef __typeof__(&material_interface_verify) material_interface_verifier;
typedef __typeof__(&material_interface_read) material_interface_reader;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
