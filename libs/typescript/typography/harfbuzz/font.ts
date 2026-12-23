import { Function } from 'effect';
import { exports, language_from_string } from '#/engine/helpers';
import { type Direction, type Face as EngineFace, Font as EngineFont } from '#/engine/index';
import { Face } from '#/face';
import { Memory } from '#/memory';

// --- [VALUES] --------------------------------------------------------------------------

const wasm = Memory.calls(exports, [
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
    'hb_script_from_iso15924_tag',
    'hb_style_get_value',
]);

// --- [TYPES] ---------------------------------------------------------------------------

class Font extends EngineFont {
    static readonly BaselineTag = { ROMAN: 'romn', HANGING: 'hang', IDEO_FACE_BOTTOM_OR_LEFT: 'icfb', IDEO_FACE_TOP_OR_RIGHT: 'icft', IDEO_FACE_CENTRAL: 'Icfc', IDEO_EMBOX_BOTTOM_OR_LEFT: 'ideo', IDEO_EMBOX_TOP_OR_RIGHT: 'idtp', IDEO_EMBOX_CENTRAL: 'Idce', MATH: 'math' } as const;
    static readonly MathConstant = {
        SCRIPT_PERCENT_SCALE_DOWN: 0,
        SCRIPT_SCRIPT_PERCENT_SCALE_DOWN: 1,
        DELIMITED_SUB_FORMULA_MIN_HEIGHT: 2,
        DISPLAY_OPERATOR_MIN_HEIGHT: 3,
        MATH_LEADING: 4,
        AXIS_HEIGHT: 5,
        ACCENT_BASE_HEIGHT: 6,
        FLATTENED_ACCENT_BASE_HEIGHT: 7,
        SUBSCRIPT_SHIFT_DOWN: 8,
        SUBSCRIPT_TOP_MAX: 9,
        SUBSCRIPT_BASELINE_DROP_MIN: 10,
        SUPERSCRIPT_SHIFT_UP: 11,
        SUPERSCRIPT_SHIFT_UP_CRAMPED: 12,
        SUPERSCRIPT_BOTTOM_MIN: 13,
        SUPERSCRIPT_BASELINE_DROP_MAX: 14,
        SUB_SUPERSCRIPT_GAP_MIN: 15,
        SUPERSCRIPT_BOTTOM_MAX_WITH_SUBSCRIPT: 16,
        SPACE_AFTER_SCRIPT: 17,
        UPPER_LIMIT_GAP_MIN: 18,
        UPPER_LIMIT_BASELINE_RISE_MIN: 19,
        LOWER_LIMIT_GAP_MIN: 20,
        LOWER_LIMIT_BASELINE_DROP_MIN: 21,
        STACK_TOP_SHIFT_UP: 22,
        STACK_TOP_DISPLAY_STYLE_SHIFT_UP: 23,
        STACK_BOTTOM_SHIFT_DOWN: 24,
        STACK_BOTTOM_DISPLAY_STYLE_SHIFT_DOWN: 25,
        STACK_GAP_MIN: 26,
        STACK_DISPLAY_STYLE_GAP_MIN: 27,
        STRETCH_STACK_TOP_SHIFT_UP: 28,
        STRETCH_STACK_BOTTOM_SHIFT_DOWN: 29,
        STRETCH_STACK_GAP_ABOVE_MIN: 30,
        STRETCH_STACK_GAP_BELOW_MIN: 31,
        FRACTION_NUMERATOR_SHIFT_UP: 32,
        FRACTION_NUMERATOR_DISPLAY_STYLE_SHIFT_UP: 33,
        FRACTION_DENOMINATOR_SHIFT_DOWN: 34,
        FRACTION_DENOMINATOR_DISPLAY_STYLE_SHIFT_DOWN: 35,
        FRACTION_NUMERATOR_GAP_MIN: 36,
        FRACTION_NUM_DISPLAY_STYLE_GAP_MIN: 37,
        FRACTION_RULE_THICKNESS: 38,
        FRACTION_DENOMINATOR_GAP_MIN: 39,
        FRACTION_DENOM_DISPLAY_STYLE_GAP_MIN: 40,
        SKEWED_FRACTION_HORIZONTAL_GAP: 41,
        SKEWED_FRACTION_VERTICAL_GAP: 42,
        OVERBAR_VERTICAL_GAP: 43,
        OVERBAR_RULE_THICKNESS: 44,
        OVERBAR_EXTRA_ASCENDER: 45,
        UNDERBAR_VERTICAL_GAP: 46,
        UNDERBAR_RULE_THICKNESS: 47,
        UNDERBAR_EXTRA_DESCENDER: 48,
        RADICAL_VERTICAL_GAP: 49,
        RADICAL_DISPLAY_STYLE_VERTICAL_GAP: 50,
        RADICAL_RULE_THICKNESS: 51,
        RADICAL_EXTRA_ASCENDER: 52,
        RADICAL_KERN_BEFORE_DEGREE: 53,
        RADICAL_KERN_AFTER_DEGREE: 54,
        RADICAL_DEGREE_BOTTOM_RAISE_PERCENT: 55,
    } as const;
    static readonly MathKernCorner = { TOP_RIGHT: 0, TOP_LEFT: 1, BOTTOM_RIGHT: 2, BOTTOM_LEFT: 3 } as const;
    static readonly StyleTag = { ITALIC: 'ital', OPTICAL_SIZE: 'opsz', SLANT_ANGLE: 'slnt', SLANT_RATIO: 'Slnt', WIDTH: 'wdth', WEIGHT: 'wght' } as const;

    override get face(): Face {
        return owned(super.face);
    }

    override subFont(): Font {
        const pointer = wasm.hb_font_create_sub_font(this.ptr);
        const font = new Font(pointer);
        wasm.hb_font_destroy(pointer);
        return font;
    }

    setPtem(ptem: number): void {
        wasm.hb_font_set_ptem(this.ptr, ptem);
    }

    // --- [STYLE]

    setSyntheticBold(x: number, y: number, inPlace: boolean): void {
        wasm.hb_font_set_synthetic_bold(this.ptr, x, y, globalThis.Number(inPlace));
    }

    setSyntheticSlant(slant: number): void {
        wasm.hb_font_set_synthetic_slant(this.ptr, slant);
    }

    style(tag: string): number {
        return wasm.hb_style_get_value(this.ptr, Memory.tag(tag));
    }

    // --- [BASELINES]

    getBaseline(...placed: Parameters<Font['baseline']>): number | undefined {
        const { stated, position } = this.#baseline(wasm.hb_ot_layout_get_baseline2, placed);
        return stated ? position : undefined;
    }

    baseline(tag: string, direction: Direction, script: string, language?: string): number {
        return this.#baseline(wasm.hb_ot_layout_get_baseline_with_fallback2, [tag, direction, script, language]).position;
    }

    #baseline(call: typeof wasm.hb_ot_layout_get_baseline2, [tag, direction, script, language]: Parameters<Font['baseline']>) {
        return Memory.words(wasm, 1, (pointer, view) => ({ stated: call(this.ptr, Memory.tag(tag), direction, wasm.hb_script_from_iso15924_tag(Memory.tag(script)), language === undefined ? 0 : language_from_string(language), pointer) !== 0, position: view().getInt32(0, true) }));
    }

    // --- [MATHEMATICS]

    mathConstant(constant: number): number {
        return wasm.hb_ot_math_get_constant(this.ptr, constant);
    }

    mathItalicsCorrection(glyph: number): number {
        return wasm.hb_ot_math_get_glyph_italics_correction(this.ptr, glyph);
    }

    mathTopAccentAttachment(glyph: number): number {
        return wasm.hb_ot_math_get_glyph_top_accent_attachment(this.ptr, glyph);
    }

    mathKerning(glyph: number, corner: number, height: number): number {
        return wasm.hb_ot_math_get_glyph_kerning(this.ptr, glyph, corner, height);
    }

    mathKernings(glyph: number, corner: number): readonly { readonly maxCorrectionHeight: number; readonly kernValue: number }[] {
        return Memory.rows(wasm, wasm.hb_ot_math_get_glyph_kernings, [this.ptr, glyph, corner], { width: 2 }).map(([maxCorrectionHeight = 0, kernValue = 0]) => ({ maxCorrectionHeight, kernValue }));
    }

    mathVariants(glyph: number, direction: Direction): readonly { readonly glyph: number; readonly advance: number }[] {
        return Memory.rows(wasm, wasm.hb_ot_math_get_glyph_variants, [this.ptr, glyph, direction], { width: 2 }).map(([variant = 0, advance = 0]) => ({ glyph: variant, advance }));
    }

    mathAssembly(glyph: number, direction: Direction): { readonly italicsCorrection: number; readonly parts: readonly { readonly glyph: number; readonly startConnectorLength: number; readonly endConnectorLength: number; readonly fullAdvance: number; readonly extender: boolean }[] } {
        return Memory.words(wasm, 1, (pointer, view) => {
            const parts = Memory.rows(wasm, wasm.hb_ot_math_get_glyph_assembly, [this.ptr, glyph, direction], { width: 5, rest: [pointer] }).map(([part = 0, startConnectorLength = 0, endConnectorLength = 0, fullAdvance = 0, flags = 0]) => ({
                glyph: part,
                startConnectorLength,
                endConnectorLength,
                fullAdvance,
                extender: flags % 2 === 1,
            }));
            return { italicsCorrection: view().getInt32(0, true), parts };
        });
    }

    mathMinConnectorOverlap(direction: Direction): number {
        return wasm.hb_ot_math_get_min_connector_overlap(this.ptr, direction);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const owned = Function.memoize((face: EngineFace) => (face instanceof Face ? face : new Face(face.ptr)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Font };
