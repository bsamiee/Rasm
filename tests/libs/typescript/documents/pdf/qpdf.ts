import { assert } from '@effect/vitest';
import createQpdf from '@neslinesli93/qpdf-wasm';
import { Chunk, Effect, MutableRef, Option, Predicate, Record, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Report = Schema.fromJsonString(
    Schema.StructWithRest(Schema.Struct({ qpdf: Schema.Tuple([Schema.Unknown, Schema.Record(Schema.String, Schema.Union([Schema.Struct({ value: Schema.Unknown }), Schema.Struct({ stream: Schema.Struct({ dict: Schema.Unknown }) })]))]) }), [Schema.Record(Schema.String, Schema.Unknown)]),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeEffect(Report);

const qpdf = Effect.fnUntraced(function* (bytes: Uint8Array, password = '') {
    const input = 'input.pdf';
    const run = (mode: '--check' | '--json=2') =>
        Effect.promise(async () => {
            const output = MutableRef.make(Chunk.empty<string>());
            const errors = MutableRef.make(Chunk.empty<string>());
            const module = await createQpdf({
                print: (line) => {
                    MutableRef.update(output, Chunk.append(line));
                },
                printErr: (line) => {
                    MutableRef.update(errors, Chunk.append(line));
                },
            });
            module.FS.writeFile(input, bytes);
            const code = module.callMain([input, `--password=${password}`, mode]);
            assert.strictEqual(code, 0, output.pipe(MutableRef.get, Chunk.appendAll(MutableRef.get(errors)), Chunk.join('\n')));
            return output.pipe(MutableRef.get, Chunk.join('\n'));
        });
    yield* run('--check');
    const {
        qpdf: [, objects],
        ...sections
    } = yield* run('--json=2').pipe(Effect.flatMap(decodeReport), Effect.orDie);
    const object = (key: string) => Option.map(Record.get(objects, key), (held) => ('value' in held ? held.value : held.stream.dict));
    return (...path: readonly (string | number)[]): unknown =>
        path.reduce<unknown>(
            (owner, key) => {
                const held = Predicate.hasProperty(owner, key) ? owner[key] : undefined;
                return Option.liftPredicate(held, Predicate.isString).pipe(
                    Option.flatMap((reference) => object(`obj:${reference}`)),
                    Option.getOrElse(() => held),
                );
            },
            { ...sections, trailer: Option.getOrUndefined(object('trailer')) },
        );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { qpdf };
