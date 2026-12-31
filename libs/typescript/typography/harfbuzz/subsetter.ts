import { Array, Option, Predicate, Schema, Struct } from 'effect';
import { subsetModule } from '#/engine/harfbuzz-subset';
import { MemoryMode, type SubsetSets } from '#/engine/types';
import { Memory } from '#/memory';
import { Symbols } from '#/symbols';

// --- [VALUES] --------------------------------------------------------------------------

const ENCODER = new TextEncoder();

// --- [TYPES] ---------------------------------------------------------------------------

type SubsetMemory = Memory<(typeof Symbols.reactor)[number]>;

class Owned {
    static readonly #registry = new FinalizationRegistry<DisposableStack>((resources) => {
        resources.dispose();
    });

    readonly ptr: number;
    protected readonly memory: SubsetMemory;
    readonly #resources = new DisposableStack();

    constructor(memory: SubsetMemory, ptr: number, release: Extract<(typeof Symbols.reactor)[number], `${string}_destroy`>) {
        this.memory = memory;
        this.ptr = Memory.adopt(this.#resources, ptr, memory.calls[release]);
        Owned.#registry.register(this, this.#resources, this);
    }

    [Symbol.dispose](): void {
        Owned.#registry.unregister(this);
        this.#resources.dispose();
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

class SubsetInput extends Owned {
    set(kind: SubsetSets) {
        const set = this.memory.calls.hb_subset_input_set(this.ptr, kind);
        const change = (call: SubsetMemory['calls']['hb_set_add'], values: Iterable<number | string>) =>
            Iterator.from(values).forEach((value) => {
                call(set, Predicate.isString(value) ? Memory.tag(value) : value);
            });
        const add = (values: Iterable<number | string>) => change(this.memory.calls.hb_set_add, values);
        const clear = () => {
            this.memory.calls.hb_set_clear(set);
        };
        const invert = () => {
            this.memory.calls.hb_set_invert(set);
        };
        return {
            add,
            delete: (values: Iterable<number | string>) => change(this.memory.calls.hb_set_del, values),
            clear,
            invert,
            replace: (values: Iterable<number | string>) => {
                clear();
                add(values);
            },
            all: () => {
                clear();
                invert();
            },
            values: () => (this.memory.calls.hb_set_is_inverted(set) === 0 ? this.memory.set(set) : undefined),
        };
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
        using scope = new DisposableStack();
        return calls.hb_subset_input_override_name_table(this.ptr, name, platform, encoding, language, Memory.adopt(scope, this.memory.write(bytes), calls.free), bytes.byteLength) !== 0;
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

    getAxisRange(tag: string): Readonly<Record<'min' | 'default' | 'max', number>> | undefined {
        return this.memory.outputs(this.memory.calls.hb_subset_input_get_axis_range, [this.ptr, Memory.tag(tag)], 3, ([min = 0, max = 0, middle = 0]) => ({ min, default: middle, max }), Float32Array);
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
        using scope = new DisposableStack();
        const blob = Memory.adopt(scope, calls.hb_blob_create(pointer, data.byteLength, MemoryMode.WRITABLE, pointer, this.#free), calls.hb_blob_destroy);
        return new SubsetFace(this.#memory, calls.hb_face_create(blob, index), 'hb_face_destroy');
    }

    createInput(): SubsetInput | undefined {
        const ptr = this.#memory.calls.hb_subset_input_create_or_fail();
        return ptr === 0 ? undefined : new SubsetInput(this.#memory, ptr, 'hb_subset_input_destroy');
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeTable = Schema.decodeUnknownSync(Schema.Struct({ __indirect_function_table: Schema.instanceOf(WebAssembly.Table) }));

const file = (memory: SubsetMemory, face: number): Uint8Array | undefined => {
    using scope = new DisposableStack();
    return face === 0 ? undefined : memory.blob(memory.calls.hb_face_reference_blob(Memory.adopt(scope, face, memory.calls.hb_face_destroy)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Subsetter };
