import { Array, Predicate, Schema } from 'effect';
import { Symbols } from '#/symbols';

// --- [TYPES] ---------------------------------------------------------------------------

const Call = Schema.declare((value): value is (...args: readonly number[]) => number => Predicate.isFunction(value));

class Memory<const Name extends string> {
    readonly calls: Readonly<Record<Name | (typeof Symbols.memory)[number], typeof Call.Type>>;
    readonly #memory: WebAssembly.Memory;

    constructor(exports: object, names: readonly Name[]) {
        this.calls = Schema.decodeUnknownSync(Schema.Record(Schema.Literals([...Symbols.memory, ...names]), Call))(exports);
        this.#memory = decodeExports(exports).memory;
    }

    static readonly tag = (text: string): number => {
        const [characters = ''] = text.slice(0, 4).split('\0', 1);
        return characters === '' ? 0 : new DataView(Uint8Array.from(characters.padEnd(4), (character) => character.charCodeAt(0)).buffer).getUint32(0);
    };

    get buffer(): ArrayBuffer {
        return this.#memory.buffer;
    }

    write(data: Uint8Array): number {
        const pointer = this.calls.malloc(data.byteLength);
        new Uint8Array(this.buffer, pointer, data.byteLength).set(data);
        return pointer;
    }

    words<A>(count: number, use: (pointer: number, view: () => DataView) => A): A {
        const bytes = count * Uint32Array.BYTES_PER_ELEMENT;
        using scope = new DisposableStack();
        const pointer = scope.adopt(this.calls.malloc(bytes), (address) => {
            this.calls.free(address);
        });
        return use(pointer, () => new DataView(this.buffer, pointer, bytes));
    }

    outputs<A>(call: typeof Call.Type, args: readonly number[], count: number, read: (buffer: ArrayBuffer) => A): A | undefined {
        return this.words(count, (pointer) => (call(...args, ...Array.makeBy(count, (index) => pointer + index * Uint32Array.BYTES_PER_ELEMENT)) === 0 ? undefined : read(this.buffer.slice(pointer, pointer + count * Uint32Array.BYTES_PER_ELEMENT))));
    }

    rows(call: typeof Call.Type, args: readonly number[], { width = 1, rest = [] }: { readonly width?: number; readonly rest?: readonly number[] } = {}): number[][] {
        return this.words(1, (count, view) => {
            view().setUint32(0, 0, true);
            const total = call(...args, 0, count, 0, ...rest);
            return this.words(total * width, (pointer) => {
                view().setUint32(0, total, true);
                call(...args, 0, count, pointer, ...rest);
                return Array.chunksOf(new Int32Array(this.buffer, pointer, view().getUint32(0, true) * width), width);
            });
        });
    }

    blob(blob: number): Uint8Array | undefined {
        const length = this.calls.hb_blob_get_length(blob);
        const bytes = length === 0 ? undefined : new Uint8Array(this.buffer, this.calls.hb_blob_get_data(blob, 0), length).slice();
        this.calls.hb_blob_destroy(blob);
        return bytes;
    }

    set(set: number): Uint32Array {
        const population = this.calls.hb_set_get_population(set);
        return this.words(population, (pointer) => new Uint32Array(this.buffer, pointer, this.calls.hb_set_next_many(set, -1, pointer, population)).slice());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeExports = Schema.decodeUnknownSync(Schema.Struct({ memory: Schema.instanceOf(WebAssembly.Memory) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Memory };
