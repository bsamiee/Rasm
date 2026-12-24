// --- [VALUES] --------------------------------------------------------------------------

const common = ['hb_blob_destroy', 'hb_blob_get_data', 'hb_blob_get_length', 'hb_set_get_population', 'hb_set_next_many'] as const;
const script = ['hb_script_from_iso15924_tag'] as const;

const face = [
    'hb_aat_layout_feature_selector_get_feature_tags',
    'hb_aat_layout_feature_type_get_name_id',
    'hb_aat_layout_feature_type_get_selector_infos',
    'hb_aat_layout_get_feature_types',
    'hb_face_collect_unicodes',
    'hb_face_count',
    'hb_face_get_glyph_count',
    'hb_face_get_table_tags',
    'hb_face_reference_table',
    'hb_ot_color_glyph_reference_svg',
    'hb_ot_color_has_svg',
    'hb_ot_layout_feature_get_characters',
    'hb_ot_layout_get_extender_glyphs',
    'hb_ot_layout_lookup_collect_glyphs',
    'hb_ot_layout_lookup_get_glyph_alternates',
    'hb_ot_layout_table_select_script',
    'hb_ot_math_has_data',
    'hb_ot_math_is_glyph_extended_shape',
    'hb_ot_meta_get_entry_tags',
    'hb_ot_meta_reference_entry',
    'hb_ot_name_get_record_language',
    'hb_ot_var_get_axis_count',
    'hb_ot_var_get_named_instance_count',
    'hb_ot_var_named_instance_get_design_coords',
    'hb_ot_var_named_instance_get_postscript_name_id',
    'hb_ot_var_named_instance_get_subfamily_name_id',
    ...script,
    'hb_set_create',
    'hb_set_destroy',
] as const;

const font = [
    'hb_font_create_sub_font',
    'hb_font_destroy',
    'hb_font_set_ptem',
    'hb_font_set_synthetic_bold',
    'hb_font_set_synthetic_slant',
    'hb_ot_layout_get_baseline2',
    'hb_ot_layout_get_baseline_with_fallback2',
    'hb_ot_math_get_constant',
    'hb_ot_math_get_glyph_assembly',
    'hb_ot_math_get_glyph_italics_correction',
    'hb_ot_math_get_glyph_kerning',
    'hb_ot_math_get_glyph_kernings',
    'hb_ot_math_get_glyph_top_accent_attachment',
    'hb_ot_math_get_glyph_variants',
    'hb_ot_math_get_min_connector_overlap',
    ...script,
    'hb_style_get_value',
] as const;

const subset = [
    'hb_blob_create',
    'hb_face_create',
    'hb_face_destroy',
    'hb_face_reference_blob',
    'hb_map_next',
    'hb_set_add',
    'hb_set_clear',
    'hb_set_del',
    'hb_set_invert',
    'hb_set_is_inverted',
    'hb_subset_input_create_or_fail',
    'hb_subset_input_destroy',
    'hb_subset_input_get_flags',
    'hb_subset_input_keep_everything',
    'hb_subset_input_pin_all_axes_to_default',
    'hb_subset_input_pin_axis_location',
    'hb_subset_input_pin_axis_to_default',
    'hb_subset_input_set',
    'hb_subset_input_set_axis_range',
    'hb_subset_input_set_flags',
    'hb_subset_or_fail',
    'hb_subset_plan_create_or_fail',
    'hb_subset_plan_destroy',
    'hb_subset_plan_execute_or_fail',
    'hb_subset_plan_new_to_old_glyph_mapping',
    'hb_subset_plan_old_to_new_glyph_mapping',
    'hb_subset_plan_unicode_to_old_glyph_mapping',
] as const;

// --- [EXPORTS] -------------------------------------------------------------------------

const Symbols = { common, memory: ['free', 'malloc', ...common], face, font, subset, reactor: ['_initialize', ...subset] } as const;

export { Symbols };
