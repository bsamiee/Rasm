import { Array, Number, Option } from 'effect';
import type { Blob } from '#/engine/blob';
import { Face as EngineFace } from '#/engine/face';
import { exports, hb_untag, language_from_string, language_to_string } from '#/engine/helpers';
import { Memory } from '#/memory';
import { Symbols } from '#/symbols';

// --- [VALUES] --------------------------------------------------------------------------

const NONE = 0xff_ff;

const memory = new Memory(exports, Symbols.face);
const wasm = memory.calls;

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
        return memory.rows(wasm.hb_face_get_table_tags, [this.ptr]).flat().map(hb_untag);
    }

    override referenceTable(table: string): Uint8Array | undefined {
        return memory.blob(wasm.hb_face_reference_table(this.ptr, Memory.tag(table)));
    }

    metaTags(): string[] {
        return memory.rows(wasm.hb_ot_meta_get_entry_tags, [this.ptr]).flat().map(hb_untag);
    }

    meta(tag: string): Uint8Array | undefined {
        return memory.blob(wasm.hb_ot_meta_reference_entry(this.ptr, Memory.tag(tag)));
    }

    getNameRecordLanguage(platform: number, language: number): string | undefined {
        const pointer = wasm.hb_ot_name_get_record_language(this.ptr, platform, language);
        return pointer === 0 ? undefined : language_to_string(pointer);
    }

    // --- [VARIATIONS]

    namedInstances(): readonly { readonly subfamilyNameId: number; readonly postscriptNameId: number | undefined; readonly coordinates: readonly number[] }[] {
        const axes = wasm.hb_ot_var_get_axis_count(this.ptr);
        return globalThis.Array.from({ length: wasm.hb_ot_var_get_named_instance_count(this.ptr) }, (_, index) => {
            const postscript = wasm.hb_ot_var_named_instance_get_postscript_name_id(this.ptr, index);
            return {
                subfamilyNameId: wasm.hb_ot_var_named_instance_get_subfamily_name_id(this.ptr, index),
                postscriptNameId: postscript === 6 || Number.between(postscript, { minimum: 256, maximum: 32_767 }) ? postscript : undefined,
                coordinates: memory.words(1 + axes, (pointer, view) => {
                    view().setUint32(0, axes, true);
                    wasm.hb_ot_var_named_instance_get_design_coords(this.ptr, index, pointer, pointer + 4);
                    return globalThis.Array.from({ length: view().getUint32(0, true) }, (_coordinate, axis) => view().getFloat32(4 + axis * 4, true));
                }),
            };
        });
    }

    // --- [LAYOUT]

    hasGlyphClasses(): boolean {
        return wasm.hb_ot_layout_has_glyph_classes(this.ptr) !== 0;
    }

    opticalSize(): { readonly designSize: number; readonly subfamily: { readonly id: number; readonly nameId: number; readonly rangeStart: number; readonly rangeEnd: number } | undefined } | undefined {
        return memory.outputs(wasm.hb_ot_layout_get_size_params, [this.ptr], 5, (buffer) => {
            const [designSize = 0, id = 0, nameId = 0, rangeStart = 0, rangeEnd = 0] = new Uint32Array(buffer);
            return { designSize: designSize / 10, subfamily: id === 0 ? undefined : { id, nameId, rangeStart: rangeStart / 10, rangeEnd: rangeEnd / 10 } };
        });
    }

    requiredFeature(table: LayoutTable, script: number, language: number): { readonly index: number; readonly tag: string } | undefined {
        return memory.outputs(wasm.hb_ot_layout_language_get_required_feature, [this.ptr, Memory.tag(table), script, language], 2, (buffer) => {
            const [index = 0, tag = 0] = new Uint32Array(buffer);
            return { index, tag: hb_untag(tag) };
        });
    }

    selectTableScript(table: LayoutTable, scripts: readonly string[]): { readonly index: number; readonly tag: string; readonly requested: boolean } | undefined {
        return memory.words(2 + scripts.length, (pointer, view) => {
            scripts.forEach((script, index) => {
                view().setUint32(8 + index * 4, Memory.tag(script), true);
            });
            const requested = wasm.hb_ot_layout_table_select_script(this.ptr, Memory.tag(table), scripts.length, pointer + 8, pointer, pointer + 4) !== 0;
            const index = view().getUint32(0, true);
            return index === NONE ? undefined : { index, tag: hb_untag(view().getUint32(4, true)), requested };
        });
    }

    lookupGlyphs(table: LayoutTable, lookup: number): Readonly<Record<'before' | 'input' | 'after' | 'output', Uint32Array>> {
        const none = new Uint32Array();
        const [before = none, input = none, after = none, output = none] = collected(4, (...sets) => wasm.hb_ot_layout_lookup_collect_glyphs(this.ptr, Memory.tag(table), lookup, ...sets));
        return { before, input, after, output };
    }

    glyphAlternates(lookup: number, glyph: number): Uint32Array {
        return Uint32Array.from(memory.rows(wasm.hb_ot_layout_lookup_get_glyph_alternates, [this.ptr, lookup, glyph]).flat());
    }

    featureCharacters(table: LayoutTable, feature: number): Uint32Array {
        return Uint32Array.from(memory.rows(wasm.hb_ot_layout_feature_get_characters, [this.ptr, Memory.tag(table), feature]).flat());
    }

    extenderGlyphs(script: string, language?: string): Uint32Array {
        return Uint32Array.from(memory.rows(wasm.hb_ot_layout_get_extender_glyphs, [this.ptr, wasm.hb_script_from_iso15924_tag(Memory.tag(script)), language === undefined ? 0 : language_from_string(language)]).flat());
    }

    aatFeatures(): readonly { readonly type: number; readonly nameId: number; readonly selectors: readonly { readonly nameId: number; readonly enable: number; readonly disable: number; readonly featureTags: readonly string[] }[]; readonly defaultIndex: number | undefined }[] {
        return memory.words(1, (pointer, view) =>
            memory
                .rows(wasm.hb_aat_layout_get_feature_types, [this.ptr])
                .flatMap((types) =>
                    types.map((type) => ({
                        type,
                        nameId: wasm.hb_aat_layout_feature_type_get_name_id(this.ptr, type),
                        selectors: memory
                            .rows(wasm.hb_aat_layout_feature_type_get_selector_infos, [this.ptr, type], { width: 4, rest: [pointer] })
                            .map(([nameId = 0, enable = 0, disable = 0]) => ({ nameId, enable, disable, featureTags: memory.rows(wasm.hb_aat_layout_feature_selector_get_feature_tags, [type, enable]).flat().map(hb_untag) })),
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
        return memory.blob(wasm.hb_ot_color_glyph_reference_svg(this.ptr, glyph));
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
        const members = memory.set(set);
        wasm.hb_set_destroy(set);
        return members;
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Face };
