import { assert } from '@effect/vitest';
import { PdfDocument } from '@rasm/pdf/document';
import { Qpdf } from '@rasm/pdf/engines/qpdf';
import { Effect, Option, Predicate, Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeEffect(
    Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ qpdf: Schema.Tuple([Schema.Unknown, Schema.Record(Schema.String, Schema.Union([Schema.Struct({ value: Schema.Unknown }), Schema.Struct({ stream: Schema.Struct({ dict: Schema.Unknown }) })]))]) }), [Schema.Record(Schema.String, Schema.Unknown)])),
);

const readWithQpdf = Effect.fnUntraced(function* (source: PdfDocument | Uint8Array, password = '') {
    const bytes = source instanceof PdfDocument ? yield* source.save() : source;
    const run = Effect.fnUntraced(function* (mode: '--check' | '--json=2') {
        const { exitCode, stdout, stderr } = yield* Qpdf.run(bytes, [`--password=${password}`, mode]);
        assert.strictEqual(exitCode, 0, `${stdout}\n${stderr}`);
        return stdout;
    });
    yield* run('--check');
    const {
        qpdf: [, objects],
        ...sections
    } = yield* Effect.flatMap(run('--json=2'), decodeReport);
    const object = (key: string) => Option.map(Record.get(objects, key), (entry) => ('value' in entry ? entry.value : entry.stream.dict));
    return (...path: readonly (string | number)[]): unknown =>
        path.reduce<unknown>(
            (owner, key) => {
                const value = Predicate.hasProperty(owner, key) ? owner[key] : undefined;
                return Option.liftPredicate(value, Predicate.isString).pipe(
                    Option.flatMap((reference) => object(`obj:${reference}`)),
                    Option.getOrElse(() => value),
                );
            },
            { ...sections, trailer: Option.getOrUndefined(object('trailer')) },
        );
}, Effect.orDie);

// --- [EXPORTS] -------------------------------------------------------------------------

export { readWithQpdf };
