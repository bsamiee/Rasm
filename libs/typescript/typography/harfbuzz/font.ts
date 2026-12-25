import { Function } from 'effect';
import type { Buffer, Direction } from '#/engine/buffer';
import type { Face as EngineFace } from '#/engine/face';
import type { Feature } from '#/engine/feature';
import { Font as EngineFont } from '#/engine/font';
import { exports, hb_untag, language_from_string } from '#/engine/helpers';
import type { FontExtents, MathConstant, MathKern } from '#/engine/types';
import { Face } from '#/face';
import { Memory } from '#/memory';
import { Symbols } from '#/symbols';

// --- [VALUES] --------------------------------------------------------------------------

const memory = new Memory(exports, Symbols.font);
const wasm = memory.calls;

// --- [TYPES] ---------------------------------------------------------------------------

type Placement = readonly [direction: Direction, script: string, language?: string];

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

    // --- [LAYOUT]

    enabledFeatures(buffer: Buffer, features: readonly Feature[] = []): string[] {
        return memory.words(6 + features.length * 4, (properties, view) => {
            const count = properties + 20;
            const settings = properties + 24;
            features.forEach((feature, index) => {
                feature.writeTo(settings + index * 16);
            });
            wasm.hb_buffer_get_segment_properties(buffer.ptr, properties);
            const coordinates = wasm.hb_font_get_var_coords_normalized(this.ptr, count);
            const plan = wasm.hb_shape_plan_create_cached2(this.face.ptr, properties, settings, features.length, coordinates, view().getUint32(20, true), 0);
            const tags = memory.rows(wasm.hb_ot_shape_plan_get_feature_tags, [plan]).flat().map(hb_untag);
            wasm.hb_shape_plan_destroy(plan);
            return tags;
        });
    }

    extents(...placement: Placement): FontExtents {
        return this.#readPlacement(wasm.hb_ot_layout_get_font_extents2, [], placement, 12, (_stated, view) => ({ ascender: view.getInt32(0, true), descender: view.getInt32(4, true), lineGap: view.getInt32(8, true) }));
    }

    getBaseline(tag: string, ...placement: Placement): number | undefined {
        return this.#readPlacement(wasm.hb_ot_layout_get_baseline2, [Memory.tag(tag)], placement, 1, (isDefined, view) => (isDefined ? view.getInt32(0, true) : undefined));
    }

    baseline(tag: string, ...placement: Placement): number {
        return this.#readPlacement(wasm.hb_ot_layout_get_baseline_with_fallback2, [Memory.tag(tag)], placement, 1, (_stated, view) => view.getInt32(0, true));
    }

    #readPlacement<A>(call: typeof wasm.hb_ot_layout_get_font_extents2, args: readonly number[], [direction, script, language]: Placement, count: number, read: (isDefined: boolean, view: DataView) => A): A {
        return memory.words(count, (pointer, view) => read(call(this.ptr, ...args, direction, wasm.hb_script_from_iso15924_tag(Memory.tag(script)), language === undefined ? 0 : language_from_string(language), pointer) !== 0, view()));
    }

    // --- [MATHEMATICS]

    mathConstant(constant: MathConstant): number {
        return wasm.hb_ot_math_get_constant(this.ptr, constant);
    }

    mathItalicsCorrection(glyph: number): number {
        return wasm.hb_ot_math_get_glyph_italics_correction(this.ptr, glyph);
    }

    mathTopAccentAttachment(glyph: number): number {
        return wasm.hb_ot_math_get_glyph_top_accent_attachment(this.ptr, glyph);
    }

    mathKerning(glyph: number, corner: MathKern, height: number): number {
        return wasm.hb_ot_math_get_glyph_kerning(this.ptr, glyph, corner, height);
    }

    mathKernings(glyph: number, corner: MathKern): readonly { readonly maxCorrectionHeight: number; readonly kernValue: number }[] {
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
