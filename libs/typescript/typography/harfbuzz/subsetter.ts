import { Array, Option, Predicate, Schema, Struct } from 'effect';
import { subsetModule } from '#/engine/harfbuzz-subset';
import { MemoryMode, type SubsetSets } from '#/engine/types';
import { Memory } from '#/memory';
import { Symbols } from '#/symbols';

// --- [TYPES] ---------------------------------------------------------------------------

type SubsetMemory = Memory<(typeof Symbols.reactor)[number]>;

class Owned {
    static readonly #registry = new FinalizationRegistry<() => void>((release) => {
        release();
    });
    protected readonly memory: SubsetMemory;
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
    preprocess(): SubsetFace {
        return new SubsetFace(this.memory, this.memory.calls.hb_subset_preprocess(this.ptr), 'hb_face_destroy');
    }

    createPlan(input: SubsetInput): SubsetPlan | undefined {
        const ptr = this.memory.calls.hb_subset_plan_create_or_fail(this.ptr, input.ptr);
        return ptr === 0 ? undefined : new SubsetPlan(this.memory, ptr, 'hb_subset_plan_destroy');
    }

    subset(input: SubsetInput): Uint8Array | undefined {
        return file(this.memory, this.memory.calls.hb_subset_or_fail(this.ptr, input.ptr));
    }
}

class SubsetSet {
    readonly #memory: SubsetMemory;
    readonly #ptr: number;

    constructor(memory: SubsetMemory, ptr: number) {
        this.#memory = memory;
        this.#ptr = ptr;
    }

    add(values: Iterable<number> | readonly string[]): void {
        this.#each(this.#memory.calls.hb_set_add, values);
    }

    delete(values: Iterable<number> | readonly string[]): void {
        this.#each(this.#memory.calls.hb_set_del, values);
    }

    clear(): void {
        this.#memory.calls.hb_set_clear(this.#ptr);
    }

    invert(): void {
        this.#memory.calls.hb_set_invert(this.#ptr);
    }

    values(): Uint32Array | undefined {
        return this.#memory.calls.hb_set_is_inverted(this.#ptr) === 0 ? this.#memory.set(this.#ptr) : undefined;
    }

    #each(call: SubsetMemory['calls']['hb_set_add'], values: Iterable<number | string>): void {
        Iterator.from(values).forEach((value) => {
            call(this.#ptr, Predicate.isString(value) ? Memory.tag(value) : value);
        });
    }
}

class SubsetInput extends Owned {
    set(kind: SubsetSets): SubsetSet {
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

    overrideName(name: number, text?: string, { platform = 3, encoding = 1, language = 0x04_09 }: { readonly platform?: number; readonly encoding?: number; readonly language?: number } = {}): boolean {
        const { calls } = this.memory;
        const bytes = ENCODER.encode(text);
        const pointer = this.memory.write(bytes);
        const isOverridden = calls.hb_subset_input_override_name_table(this.ptr, name, platform, encoding, language, pointer, bytes.byteLength) !== 0;
        calls.free(pointer);
        return isOverridden;
    }

    // --- [AXES]

    pinAllAxesToDefault(face: SubsetFace): boolean {
        return this.memory.calls.hb_subset_input_pin_all_axes_to_default(this.ptr, face.ptr) !== 0;
    }

    pinAxisToDefault(face: SubsetFace, tag: string): boolean {
        return this.memory.calls.hb_subset_input_pin_axis_to_default(this.ptr, face.ptr, Memory.tag(tag)) !== 0;
    }

    pinAxisLocation(face: SubsetFace, tag: string, value: number): boolean {
        return this.memory.calls.hb_subset_input_pin_axis_location(this.ptr, face.ptr, Memory.tag(tag), value) !== 0;
    }

    getAxisRange(tag: string): Readonly<Record<'min' | 'default' | 'max', number>> | undefined {
        return this.memory.outputs(this.memory.calls.hb_subset_input_get_axis_range, [this.ptr, Memory.tag(tag)], 3, (buffer) => {
            const [min = 0, max = 0, middle = 0] = new Float32Array(buffer);
            return { min, default: middle, max };
        });
    }

    setAxisRange(face: SubsetFace, tag: string, { min = Number.NaN, default: middle = Number.NaN, max = Number.NaN }: Readonly<Partial<Record<'min' | 'default' | 'max', number | undefined>>>): boolean {
        return this.memory.calls.hb_subset_input_set_axis_range(this.ptr, face.ptr, Memory.tag(tag), min, max, middle) !== 0;
    }
}

class SubsetPlan extends Owned {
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
    readonly #memory: SubsetMemory;
    readonly #free: number;

    private constructor(memory: SubsetMemory, free: number) {
        this.#memory = memory;
        this.#free = free;
    }

    static readonly instantiate = (module: WebAssembly.Module = subsetModule): Promise<Subsetter> =>
        WebAssembly.instantiate(module).then(({ exports }) => {
            const memory = new Memory(exports, Symbols.reactor);
            Struct.get(memory.calls, '_initialize')();
            return new Subsetter(memory, Struct.get(decodeTable(exports), '__indirect_function_table').grow(1, memory.calls.free));
        });

    createFace(data: Uint8Array, index = 0): SubsetFace {
        const { calls } = this.#memory;
        const pointer = this.#memory.write(data);
        const blob = calls.hb_blob_create(pointer, data.byteLength, MemoryMode.WRITABLE, pointer, this.#free);
        const face = calls.hb_face_create(blob, index);
        calls.hb_blob_destroy(blob);
        return new SubsetFace(this.#memory, face, 'hb_face_destroy');
    }

    createInput(): SubsetInput | undefined {
        const ptr = this.#memory.calls.hb_subset_input_create_or_fail();
        return ptr === 0 ? undefined : new SubsetInput(this.#memory, ptr, 'hb_subset_input_destroy');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ENCODER = new TextEncoder();

const decodeTable = Schema.decodeUnknownSync(Schema.Struct({ __indirect_function_table: Schema.instanceOf(WebAssembly.Table) }));

const file = (memory: SubsetMemory, face: number): Uint8Array | undefined => {
    const data = face === 0 ? undefined : memory.blob(memory.calls.hb_face_reference_blob(face));
    memory.calls.hb_face_destroy(face);
    return data;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subsetter };
