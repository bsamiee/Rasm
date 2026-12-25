import { Array, Option, Predicate, Struct } from 'effect';
import { Memory } from '#/memory';
import { Symbols } from '#/symbols';

// --- [TYPES] ---------------------------------------------------------------------------

type SubsetMemory = Memory<(typeof Symbols.reactor)[number]>;

class Owned {
    static readonly #registry = new FinalizationRegistry<() => void>((release) => {
        release();
    });
    readonly memory: SubsetMemory;
    readonly ptr: number;
    readonly #release: () => void;

    constructor(memory: SubsetMemory, ptr: number, release: Extract<(typeof Symbols.reactor)[number], `${string}_destroy`>) {
        this.memory = memory;
        this.ptr = ptr;
        this.#release = () => {
            memory.calls[release](ptr);
        };
        Owned.#registry.register(this, this.#release, this);
    }

    [Symbol.dispose](): void {
        if (Owned.#registry.unregister(this)) {
            this.#release();
        }
    }
}

class SubsetFace extends Owned {
    constructor(memory: SubsetMemory, data: Uint8Array, index: number) {
        const { calls } = memory;
        const blob = memory.words(Math.ceil(data.byteLength / 4), (pointer) => {
            new Uint8Array(memory.buffer, pointer, data.byteLength).set(data);
            return calls.hb_blob_create(pointer, data.byteLength, 0, 0, 0);
        });
        super(memory, calls.hb_face_create(blob, index), 'hb_face_destroy');
        calls.hb_blob_destroy(blob);
    }
}

class SubsetSet {
    readonly #memory: SubsetMemory;
    readonly ptr: number;

    constructor(memory: SubsetMemory, ptr: number) {
        this.#memory = memory;
        this.ptr = ptr;
    }

    add(values: Iterable<number> | readonly string[]): void {
        Iterator.from<number | string>(values).forEach((value) => {
            this.#memory.calls.hb_set_add(this.ptr, member(value));
        });
    }

    delete(values: Iterable<number> | readonly string[]): void {
        Iterator.from<number | string>(values).forEach((value) => {
            this.#memory.calls.hb_set_del(this.ptr, member(value));
        });
    }

    clear(): void {
        this.#memory.calls.hb_set_clear(this.ptr);
    }

    invert(): void {
        this.#memory.calls.hb_set_invert(this.ptr);
    }

    values(): Uint32Array | undefined {
        return this.#memory.calls.hb_set_is_inverted(this.ptr) === 0 ? this.#memory.set(this.ptr) : undefined;
    }
}

class SubsetInput extends Owned {
    constructor(memory: SubsetMemory, ptr: number) {
        super(memory, ptr, 'hb_subset_input_destroy');
    }

    set(kind: number): SubsetSet {
        return new SubsetSet(this.memory, this.memory.calls.hb_subset_input_set(this.ptr, kind));
    }

    getFlags(): number {
        return this.memory.calls.hb_subset_input_get_flags(this.ptr);
    }

    setFlags(flags: number): void {
        this.memory.calls.hb_subset_input_set_flags(this.ptr, flags);
    }

    keepEverything(): void {
        this.memory.calls.hb_subset_input_keep_everything(this.ptr);
    }

    pinAllAxesToDefault(face: SubsetFace): boolean {
        return this.memory.calls.hb_subset_input_pin_all_axes_to_default(this.ptr, face.ptr) !== 0;
    }

    pinAxisToDefault(face: SubsetFace, tag: string): boolean {
        return this.memory.calls.hb_subset_input_pin_axis_to_default(this.ptr, face.ptr, Memory.tag(tag)) !== 0;
    }

    pinAxisLocation(face: SubsetFace, tag: string, value: number): boolean {
        return this.memory.calls.hb_subset_input_pin_axis_location(this.ptr, face.ptr, Memory.tag(tag), value) !== 0;
    }

    setAxisRange(face: SubsetFace, tag: string, min = Number.NaN, max = Number.NaN, initial = Number.NaN): boolean {
        return this.memory.calls.hb_subset_input_set_axis_range(this.ptr, face.ptr, Memory.tag(tag), min, max, initial) !== 0;
    }
}

class SubsetPlan extends Owned {
    constructor(memory: SubsetMemory, ptr: number) {
        super(memory, ptr, 'hb_subset_plan_destroy');
    }

    execute(): Uint8Array | undefined {
        return file(this.memory, this.memory.calls.hb_subset_plan_execute_or_fail(this.ptr));
    }

    oldToNewGlyphMapping(): Map<number, number> {
        return this.#mapping(this.memory.calls.hb_subset_plan_old_to_new_glyph_mapping(this.ptr));
    }

    newToOldGlyphMapping(): Map<number, number> {
        return this.#mapping(this.memory.calls.hb_subset_plan_new_to_old_glyph_mapping(this.ptr));
    }

    unicodeToOldGlyphMapping(): Map<number, number> {
        return this.#mapping(this.memory.calls.hb_subset_plan_unicode_to_old_glyph_mapping(this.ptr));
    }

    #mapping(map: number): Map<number, number> {
        return this.memory.words(3, (pointer, view) => {
            view().setInt32(0, -1, true);
            return new Map(Array.unfold(undefined, () => (this.memory.calls.hb_map_next(map, pointer, pointer + 4, pointer + 8) === 0 ? Option.none() : Option.some([[view().getUint32(4, true), view().getUint32(8, true)] as const, undefined]))));
        });
    }
}

class Subsetter {
    readonly memory: SubsetMemory;

    private constructor(memory: SubsetMemory) {
        this.memory = memory;
    }

    static readonly instantiate = (module: WebAssembly.Module): Promise<Subsetter> =>
        WebAssembly.instantiate(module).then(({ exports }) => {
            const memory = new Memory(exports, Symbols.reactor);
            Struct.get(memory.calls, '_initialize')();
            return new Subsetter(memory);
        });

    createFace(data: Uint8Array, index = 0): SubsetFace {
        return new SubsetFace(this.memory, data, index);
    }

    createInput(): SubsetInput | undefined {
        const ptr = this.memory.calls.hb_subset_input_create_or_fail();
        return ptr === 0 ? undefined : new SubsetInput(this.memory, ptr);
    }

    createPlan(face: SubsetFace, input: SubsetInput): SubsetPlan | undefined {
        const ptr = this.memory.calls.hb_subset_plan_create_or_fail(face.ptr, input.ptr);
        return ptr === 0 ? undefined : new SubsetPlan(this.memory, ptr);
    }

    subset(face: SubsetFace, input: SubsetInput): Uint8Array | undefined {
        return file(this.memory, this.memory.calls.hb_subset_or_fail(face.ptr, input.ptr));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const member = (value: number | string): number => (Predicate.isString(value) ? Memory.tag(value) : value);

const file = (memory: SubsetMemory, face: number): Uint8Array | undefined => {
    const data = face === 0 ? undefined : memory.blob(memory.calls.hb_face_reference_blob(face));
    memory.calls.hb_face_destroy(face);
    return data;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subsetter };
