import { Array, Option, Predicate, Struct } from 'effect';
import { Memory } from '#/memory';

// --- [TYPES] ---------------------------------------------------------------------------

type Exports = ReturnType<typeof decode>;

class Owned {
    static readonly #registry = new FinalizationRegistry<() => void>((release) => {
        release();
    });
    readonly wasm: Exports;
    readonly ptr: number;
    readonly #release: () => void;

    constructor(wasm: Exports, ptr: number, release: 'hb_face_destroy' | 'hb_subset_input_destroy' | 'hb_subset_plan_destroy') {
        this.wasm = wasm;
        this.ptr = ptr;
        this.#release = () => {
            wasm[release](ptr);
        };
        Owned.#registry.register(this, this.#release, this);
    }

    readonly destroy = (): void => (Owned.#registry.unregister(this) ? this.#release() : undefined);
}

class SubsetFace extends Owned {
    constructor(wasm: Exports, data: Uint8Array, index: number) {
        const pointer = wasm.malloc(data.byteLength);
        new Uint8Array(wasm.memory.buffer, pointer, data.byteLength).set(data);
        const blob = wasm.hb_blob_create(pointer, data.byteLength, 0, 0, 0);
        wasm.free(pointer);
        super(wasm, wasm.hb_face_create(blob, index), 'hb_face_destroy');
        wasm.hb_blob_destroy(blob);
    }
}

class SubsetSet {
    readonly #wasm: Exports;
    readonly ptr: number;

    constructor(wasm: Exports, ptr: number) {
        this.#wasm = wasm;
        this.ptr = ptr;
    }

    add(values: Iterable<number> | readonly string[]): void {
        Iterator.from<number | string>(values).forEach((value) => {
            this.#wasm.hb_set_add(this.ptr, member(value));
        });
    }

    delete(values: Iterable<number> | readonly string[]): void {
        Iterator.from<number | string>(values).forEach((value) => {
            this.#wasm.hb_set_del(this.ptr, member(value));
        });
    }

    clear(): void {
        this.#wasm.hb_set_clear(this.ptr);
    }

    invert(): void {
        this.#wasm.hb_set_invert(this.ptr);
    }

    values(): Uint32Array | undefined {
        return this.#wasm.hb_set_is_inverted(this.ptr) === 0 ? Memory.members(this.#wasm, this.ptr) : undefined;
    }
}

class SubsetInput extends Owned {
    constructor(wasm: Exports, ptr: number) {
        super(wasm, ptr, 'hb_subset_input_destroy');
    }

    set(kind: number): SubsetSet {
        return new SubsetSet(this.wasm, this.wasm.hb_subset_input_set(this.ptr, kind));
    }

    getFlags(): number {
        return this.wasm.hb_subset_input_get_flags(this.ptr);
    }

    setFlags(flags: number): void {
        this.wasm.hb_subset_input_set_flags(this.ptr, flags);
    }

    keepEverything(): void {
        this.wasm.hb_subset_input_keep_everything(this.ptr);
    }

    pinAllAxesToDefault(face: SubsetFace): boolean {
        return this.wasm.hb_subset_input_pin_all_axes_to_default(this.ptr, face.ptr) !== 0;
    }

    pinAxisToDefault(face: SubsetFace, tag: string): boolean {
        return this.wasm.hb_subset_input_pin_axis_to_default(this.ptr, face.ptr, Memory.tag(tag)) !== 0;
    }

    pinAxisLocation(face: SubsetFace, tag: string, value: number): boolean {
        return this.wasm.hb_subset_input_pin_axis_location(this.ptr, face.ptr, Memory.tag(tag), value) !== 0;
    }

    setAxisRange(face: SubsetFace, tag: string, min = Number.NaN, max = Number.NaN, initial = Number.NaN): boolean {
        return this.wasm.hb_subset_input_set_axis_range(this.ptr, face.ptr, Memory.tag(tag), min, max, initial) !== 0;
    }
}

class SubsetPlan extends Owned {
    constructor(wasm: Exports, ptr: number) {
        super(wasm, ptr, 'hb_subset_plan_destroy');
    }

    execute(): Uint8Array | undefined {
        return file(this.wasm, this.wasm.hb_subset_plan_execute_or_fail(this.ptr));
    }

    oldToNewGlyphMapping(): Map<number, number> {
        return this.#mapping(this.wasm.hb_subset_plan_old_to_new_glyph_mapping(this.ptr));
    }

    newToOldGlyphMapping(): Map<number, number> {
        return this.#mapping(this.wasm.hb_subset_plan_new_to_old_glyph_mapping(this.ptr));
    }

    unicodeToOldGlyphMapping(): Map<number, number> {
        return this.#mapping(this.wasm.hb_subset_plan_unicode_to_old_glyph_mapping(this.ptr));
    }

    #mapping(map: number): Map<number, number> {
        return Memory.words(this.wasm, 3, (pointer, view) => {
            view().setInt32(0, -1, true);
            return new Map(
                Array.unfold(undefined, () => Option.liftPredicate([view().getUint32(4, true), view().getUint32(8, true)] as const, () => this.wasm.hb_map_next(map, pointer, pointer + 4, pointer + 8) !== 0).pipe(Option.map(() => [[view().getUint32(4, true), view().getUint32(8, true)] as const, undefined]))),
            );
        });
    }
}

class Subsetter {
    static readonly Flag = {
        DEFAULT: 0x0,
        NO_HINTING: 0x1,
        RETAIN_GIDS: 0x2,
        DESUBROUTINIZE: 0x4,
        NAME_LEGACY: 0x8,
        SET_OVERLAPS_FLAG: 0x10,
        PASSTHROUGH_UNRECOGNIZED: 0x20,
        NOTDEF_OUTLINE: 0x40,
        GLYPH_NAMES: 0x80,
        NO_PRUNE_UNICODE_RANGES: 0x1_00,
        NO_LAYOUT_CLOSURE: 0x2_00,
        OPTIMIZE_IUP_DELTAS: 0x4_00,
        NO_BIDI_CLOSURE: 0x8_00,
        IFTB_REQUIREMENTS: 0x10_00,
        RETAIN_NUM_GLYPHS: 0x20_00,
        DOWNGRADE_CFF2: 0x40_00,
        CFF_IDENTITY_CHARSET: 0x80_00,
    } as const;
    static readonly Sets = { GLYPH_INDEX: 0, UNICODE: 1, NO_SUBSET_TABLE_TAG: 2, DROP_TABLE_TAG: 3, NAME_ID: 4, NAME_LANG_ID: 5, LAYOUT_FEATURE_TAG: 6, LAYOUT_SCRIPT_TAG: 7 } as const;

    readonly wasm: Exports;

    private constructor(wasm: Exports) {
        this.wasm = wasm;
    }

    static readonly instantiate = (module: WebAssembly.Module): Promise<Subsetter> =>
        WebAssembly.instantiate(module).then(({ exports }) => {
            const wasm = decode(exports);
            Struct.get(wasm, '_initialize')();
            return new Subsetter(wasm);
        });

    createFace(data: Uint8Array, index = 0): SubsetFace {
        return new SubsetFace(this.wasm, data, index);
    }

    createInput(): SubsetInput | undefined {
        const ptr = this.wasm.hb_subset_input_create_or_fail();
        return ptr === 0 ? undefined : new SubsetInput(this.wasm, ptr);
    }

    createPlan(face: SubsetFace, input: SubsetInput): SubsetPlan | undefined {
        const ptr = this.wasm.hb_subset_plan_create_or_fail(face.ptr, input.ptr);
        return ptr === 0 ? undefined : new SubsetPlan(this.wasm, ptr);
    }

    subset(face: SubsetFace, input: SubsetInput): Uint8Array | undefined {
        return file(this.wasm, this.wasm.hb_subset_or_fail(face.ptr, input.ptr));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const member = (value: number | string): number => (Predicate.isString(value) ? Memory.tag(value) : value);

const decode = (exports: WebAssembly.Exports) =>
    Memory.calls(exports, [
        '_initialize',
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
    ]);

const file = (wasm: Exports, face: number): Uint8Array | undefined => {
    const data = face === 0 ? undefined : Memory.bytes(wasm, wasm.hb_face_reference_blob(face));
    wasm.hb_face_destroy(face);
    return data;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subsetter };
