import { Array, Predicate, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SHARED = ['free', 'hb_blob_destroy', 'hb_blob_get_data', 'hb_blob_get_length', 'hb_set_get_population', 'hb_set_next_many', 'malloc'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Call = Schema.declare((value): value is (...args: readonly number[]) => number => Predicate.isFunction(value));

type Exports = { readonly memory: WebAssembly.Memory } & Readonly<Record<(typeof SHARED)[number], typeof Call.Type>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const tagFromString = (text: string): number => {
    const [held = ''] = text.slice(0, 4).split('\0', 1);
    return held === '' ? 0 : new DataView(Uint8Array.from(held.padEnd(4), (character) => character.charCodeAt(0)).buffer).getUint32(0);
};

const decodeMemory = Schema.decodeUnknownSync(Schema.Struct({ memory: Schema.instanceOf(WebAssembly.Memory) }));

const Memory = {
    calls: <const Name extends string>(exports: object, names: readonly Name[]) => ({ ...decodeMemory(exports), ...Schema.decodeUnknownSync(Schema.Struct(Struct.Record([...SHARED, ...names], Call)))(exports) }),
    words: <A>(wasm: Exports, count: number, use: (pointer: number, view: () => DataView) => A): A => {
        const pointer = wasm.malloc(count * 4);
        const result = use(pointer, () => new DataView(wasm.memory.buffer, pointer, count * 4));
        wasm.free(pointer);
        return result;
    },
    bytes: (wasm: Exports, blob: number): Uint8Array | undefined => {
        const length = wasm.hb_blob_get_length(blob);
        const held = length === 0 ? undefined : new Uint8Array(wasm.memory.buffer, wasm.hb_blob_get_data(blob, 0), length).slice();
        wasm.hb_blob_destroy(blob);
        return held;
    },
    members: (wasm: Exports, set: number): Uint32Array => {
        const population = wasm.hb_set_get_population(set);
        return Memory.words(wasm, population, (pointer) => new Uint32Array(wasm.memory.buffer, pointer, wasm.hb_set_next_many(set, -1, pointer, population)).slice());
    },
    rows: (wasm: Exports, call: typeof Call.Type, args: readonly number[], { width = 1, rest = [] }: { readonly width?: number; readonly rest?: readonly number[] } = {}): number[][] =>
        Memory.words(wasm, 1, (count, view) => {
            view().setUint32(0, 0, true);
            const total = call(...args, 0, count, 0, ...rest);
            return Memory.words(wasm, total * width, (pointer) => {
                view().setUint32(0, total, true);
                call(...args, 0, count, pointer, ...rest);
                return Array.chunksOf(new Int32Array(wasm.memory.buffer, pointer, view().getUint32(0, true) * width), width);
            });
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memory, tagFromString };
