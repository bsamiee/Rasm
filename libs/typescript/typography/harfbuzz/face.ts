import { Array, Number, Option } from 'effect';
import { exports, hb_untag, language_from_string, language_to_string, string_to_ascii_ptr } from '#/engine/helpers';
import { type Blob, Face as EngineFace } from '#/engine/index';
import { Memory, tagFromString } from '#/memory';

// --- [VALUES] --------------------------------------------------------------------------

const NONE = 0xff_ff;

const wasm = Memory.calls(exports, [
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
    'hb_script_from_string',
    'hb_set_create',
    'hb_set_destroy',
]);

// --- [TYPES] ---------------------------------------------------------------------------

type LayoutTable = Parameters<EngineFace['getTableScriptTags']>[0];

class Face extends EngineFace {
    static readonly count = (blob: Blob): number => wasm.hb_face_count(blob.ptr);

    glyphCount(): number {
        return wasm.hb_face_get_glyph_count(this.ptr);
    }

    override collectUnicodes(): Uint32Array {
        const [unicodes = new Uint32Array()] = collected(1, (set = 0) => wasm.hb_face_collect_unicodes(this.ptr, set));
        return unicodes;
    }

    // --- [TABLES]

    tableTags(): string[] {
        return Memory.rows(wasm, wasm.hb_face_get_table_tags, [this.ptr]).flat().map(hb_untag);
    }

    override referenceTable(table: string): Uint8Array | undefined {
        return Memory.bytes(wasm, wasm.hb_face_reference_table(this.ptr, tagFromString(table)));
    }

    metaTags(): string[] {
        return Memory.rows(wasm, wasm.hb_ot_meta_get_entry_tags, [this.ptr]).flat().map(hb_untag);
    }

    meta(tag: string): Uint8Array | undefined {
        return Memory.bytes(wasm, wasm.hb_ot_meta_reference_entry(this.ptr, tagFromString(tag)));
    }

    getNameRecordLanguage(platform: number, language: number): string | undefined {
        const held = wasm.hb_ot_name_get_record_language(this.ptr, platform, language);
        return held === 0 ? undefined : language_to_string(held);
    }

    // --- [VARIATIONS]

    namedInstances(): readonly { readonly subfamilyNameId: number; readonly postscriptNameId: number | undefined; readonly coordinates: readonly number[] }[] {
        const axes = wasm.hb_ot_var_get_axis_count(this.ptr);
        return globalThis.Array.from({ length: wasm.hb_ot_var_get_named_instance_count(this.ptr) }, (_, index) => {
            const postscript = wasm.hb_ot_var_named_instance_get_postscript_name_id(this.ptr, index);
            return {
                subfamilyNameId: wasm.hb_ot_var_named_instance_get_subfamily_name_id(this.ptr, index),
                postscriptNameId: postscript === NONE ? undefined : postscript,
                coordinates: Memory.words(wasm, 1 + axes, (pointer, view) => {
                    view().setUint32(0, axes, true);
                    wasm.hb_ot_var_named_instance_get_design_coords(this.ptr, index, pointer, pointer + 4);
                    return globalThis.Array.from({ length: view().getUint32(0, true) }, (_coordinate, axis) => view().getFloat32(4 + axis * 4, true));
                }),
            };
        });
    }

    // --- [LAYOUT]

    selectTableScript(table: LayoutTable, scripts: readonly string[]): { readonly index: number; readonly tag: string; readonly requested: boolean } | undefined {
        return Memory.words(wasm, 2 + scripts.length, (pointer, view) => {
            scripts.forEach((script, index) => {
                view().setUint32(8 + index * 4, tagFromString(script), true);
            });
            const requested = wasm.hb_ot_layout_table_select_script(this.ptr, tagFromString(table), scripts.length, pointer + 8, pointer, pointer + 4) !== 0;
            const index = view().getUint32(0, true);
            return index === NONE ? undefined : { index, tag: hb_untag(view().getUint32(4, true)), requested };
        });
    }

    lookupGlyphs(table: LayoutTable, lookup: number): Readonly<Record<'before' | 'input' | 'after' | 'output', Uint32Array>> {
        const none = new Uint32Array();
        const [before = none, input = none, after = none, output = none] = collected(4, (...sets) => wasm.hb_ot_layout_lookup_collect_glyphs(this.ptr, tagFromString(table), lookup, ...sets));
        return { before, input, after, output };
    }

    glyphAlternates(lookup: number, glyph: number): Uint32Array {
        return Uint32Array.from(Memory.rows(wasm, wasm.hb_ot_layout_lookup_get_glyph_alternates, [this.ptr, lookup, glyph]).flat());
    }

    featureCharacters(table: LayoutTable, feature: number): Uint32Array {
        return Uint32Array.from(Memory.rows(wasm, wasm.hb_ot_layout_feature_get_characters, [this.ptr, tagFromString(table), feature]).flat());
    }

    extenderGlyphs(script: string, language?: string): Uint32Array {
        return Uint32Array.from(Memory.rows(wasm, wasm.hb_ot_layout_get_extender_glyphs, [this.ptr, ...locale(script, language)]).flat());
    }

    aatFeatures(): readonly { readonly type: number; readonly nameId: number; readonly selectors: readonly { readonly nameId: number; readonly enable: number; readonly disable: number; readonly featureTags: readonly string[] }[]; readonly defaultIndex: number | undefined }[] {
        return Memory.words(wasm, 1, (pointer, view) =>
            Memory.rows(wasm, wasm.hb_aat_layout_get_feature_types, [this.ptr]).flatMap((types) =>
                types.map((type) => ({
                    type,
                    nameId: wasm.hb_aat_layout_feature_type_get_name_id(this.ptr, type),
                    selectors: Memory.rows(wasm, wasm.hb_aat_layout_feature_type_get_selector_infos, [this.ptr, type], { width: 4, rest: [pointer] }).map(([nameId = 0, enable = 0, disable = 0]) => ({
                        nameId,
                        enable,
                        disable,
                        featureTags: Memory.rows(wasm, wasm.hb_aat_layout_feature_selector_get_feature_tags, [type, enable]).flat().map(hb_untag),
                    })),
                    defaultIndex: Option.getOrUndefined(Option.liftPredicate(view().getUint32(0, true), Number.isLessThan(NONE))),
                })),
            ),
        );
    }

    // --- [IMAGES]

    hasColorSvg(): boolean {
        return wasm.hb_ot_color_has_svg(this.ptr) !== 0;
    }

    glyphSvg(glyph: number): Uint8Array | undefined {
        return Memory.bytes(wasm, wasm.hb_ot_color_glyph_reference_svg(this.ptr, glyph));
    }

    // --- [MATHEMATICS]

    hasMath(): boolean {
        return wasm.hb_ot_math_has_data(this.ptr) !== 0;
    }

    mathIsExtendedShape(glyph: number): boolean {
        return wasm.hb_ot_math_is_glyph_extended_shape(this.ptr, glyph) !== 0;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const collected = (count: number, collect: (...sets: readonly number[]) => number): Uint32Array[] => {
    const sets = Array.makeBy(count, () => wasm.hb_set_create());
    collect(...sets);
    return sets.map((set) => {
        const members = Memory.members(wasm, set);
        wasm.hb_set_destroy(set);
        return members;
    });
};

const locale = (script: string, language?: string): readonly [script: number, language: number] => {
    const { ptr, length, free } = string_to_ascii_ptr(script);
    const held = wasm.hb_script_from_string(ptr, length);
    free();
    return [held, language === undefined ? 0 : language_from_string(language)];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Face, locale };
