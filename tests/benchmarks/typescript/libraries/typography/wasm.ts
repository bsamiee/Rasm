import { strictEqual } from 'node:assert/strict';
import { on } from 'node:events';
import { Worker } from 'node:worker_threads';
import { Array, Effect, Option, Schedule, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNTIMES = {
    harfbuzzjs: async () => {
        const { versionString } = await import('harfbuzzjs');
        return versionString();
    },
    icu: async () => {
        const { GraphemeClusterSegmenter } = await import('icu');
        return [...new GraphemeClusterSegmenter().segment('مَعماری')].join(',');
    },
};

// --- [MODELS] --------------------------------------------------------------------------

const Runtime = Schema.Literals(Struct.keys(RUNTIMES));
const decodeLoaded = Schema.decodeUnknownSync(Schema.Tuple([Schema.Struct({ overriddenDuration: Schema.Finite.check(Schema.isGreaterThan(0)), proof: Schema.NonEmptyString })]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const collect = Effect.gen(function* () {
    const gc = yield* Effect.fromOption(Option.fromUndefinedOr(globalThis.gc));
    yield* Effect.repeat(
        Effect.sleep('1 millis').pipe(
            Effect.andThen(
                Effect.sync(() => {
                    gc();
                }),
            ),
        ),
        Schedule.recurs(4),
    );
    yield* Effect.sleep('1 millis');
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Wasm = {
    Runtime,
    probe: (runtime: typeof Runtime.Type) => Effect.promise(RUNTIMES[runtime]),
    cold: (runtime: typeof Runtime.Type) =>
        Effect.promise(async (signal) => {
            await using worker = new Worker(new URL('./cold-load.worker.ts', import.meta.url), { workerData: runtime, execArgv: [] });
            await using replies = on(worker, 'message', { close: ['exit'], signal });
            const reply = await replies.next();
            strictEqual(reply.done, false, `${runtime} worker exited before reporting its load`);
            return Array.headNonEmpty(decodeLoaded(reply.value));
        }),
    load: Effect.fnUntraced(function* <A>(importModule: () => Promise<A>) {
        const original = WebAssembly.instantiate;
        const memories = new Set<WebAssembly.Memory>();
        const observe = (instance: WebAssembly.Instance) => {
            const { memory } = instance.exports;
            return memory instanceof WebAssembly.Memory ? memories.add(memory) : memories;
        };
        function instantiate(source: AllowSharedBufferSource, imports?: WebAssembly.Imports, options?: WebAssembly.WebAssemblyCompileOptions): Promise<WebAssembly.WebAssemblyInstantiatedSource>;
        function instantiate(source: WebAssembly.Module, imports?: WebAssembly.Imports): Promise<WebAssembly.Instance>;
        function instantiate(source: WebAssembly.Module | AllowSharedBufferSource, imports?: WebAssembly.Imports, options?: WebAssembly.WebAssemblyCompileOptions) {
            return source instanceof WebAssembly.Module
                ? original(source, imports).then((instance) => {
                      observe(instance);
                      return instance;
                  })
                : original(source, imports, options).then((result) => {
                      observe(result.instance);
                      return result;
                  });
        }
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                WebAssembly.instantiate = instantiate;
            }),
            () =>
                Effect.sync(() => {
                    WebAssembly.instantiate = original;
                }),
        );
        const module = yield* Effect.promise(importModule);
        strictEqual(memories.size, 1);
        const memory = yield* Effect.fromOption(Array.head([...memories]));
        return { module, memory };
    }, Effect.scoped),
    collect,
    stable: Effect.fnUntraced(function* (memory: WebAssembly.Memory, cycle: () => void) {
        yield* Effect.sync(cycle);
        yield* collect;
        const capacity = memory.buffer.byteLength;
        yield* Effect.repeat(
            Effect.sync(cycle).pipe(
                Effect.andThen(collect),
                Effect.tap(() => Effect.sync(() => strictEqual(memory.buffer.byteLength, capacity))),
            ),
            Schedule.recurs(31),
        );
        return capacity;
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Wasm };
