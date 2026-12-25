import { Function } from 'effect';
import { exports, language_from_string } from '#/engine/helpers';
import { type Direction, type Face as EngineFace, Font as EngineFont } from '#/engine/index';
import { Face } from '#/face';
import { Memory } from '#/memory';
import { Symbols } from '#/symbols';

// --- [VALUES] --------------------------------------------------------------------------

const memory = new Memory(exports, Symbols.font);
const wasm = memory.calls;

// --- [TYPES] ---------------------------------------------------------------------------

class Font extends EngineFont {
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
        return memory.words(1, (pointer, view) => ({ stated: call(this.ptr, Memory.tag(tag), direction, wasm.hb_script_from_iso15924_tag(Memory.tag(script)), language === undefined ? 0 : language_from_string(language), pointer) !== 0, position: view().getInt32(0, true) }));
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
        return memory.rows(wasm.hb_ot_math_get_glyph_kernings, [this.ptr, glyph, corner], { width: 2 }).map(([maxCorrectionHeight = 0, kernValue = 0]) => ({ maxCorrectionHeight, kernValue }));
    }

    mathVariants(glyph: number, direction: Direction): readonly { readonly glyph: number; readonly advance: number }[] {
        return memory.rows(wasm.hb_ot_math_get_glyph_variants, [this.ptr, glyph, direction], { width: 2 }).map(([variant = 0, advance = 0]) => ({ glyph: variant, advance }));
    }

    mathAssembly(glyph: number, direction: Direction): { readonly italicsCorrection: number; readonly parts: readonly { readonly glyph: number; readonly startConnectorLength: number; readonly endConnectorLength: number; readonly fullAdvance: number; readonly extender: boolean }[] } {
        return memory.words(1, (pointer, view) => {
            const parts = memory
                .rows(wasm.hb_ot_math_get_glyph_assembly, [this.ptr, glyph, direction], { width: 5, rest: [pointer] })
                .map(([part = 0, startConnectorLength = 0, endConnectorLength = 0, fullAdvance = 0, flags = 0]) => ({ glyph: part, startConnectorLength, endConnectorLength, fullAdvance, extender: flags % 2 === 1 }));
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
