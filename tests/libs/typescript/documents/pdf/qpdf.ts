import { assert } from '@effect/vitest';
import { Qpdf } from '@rasm/pdf/qpdf';
import { Effect, Option, Predicate, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Report = Schema.fromJsonString(
    Schema.StructWithRest(Schema.Struct({ qpdf: Schema.Tuple([Schema.Unknown, Schema.Record(Schema.String, Schema.Union([Schema.Struct({ value: Schema.Unknown }), Schema.Struct({ stream: Schema.Struct({ dict: Schema.Unknown }) })]))]) }), [Schema.Record(Schema.String, Schema.Unknown)]),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeEffect(Report);

const qpdf = Effect.fnUntraced(function* (bytes: Uint8Array, password = '') {
    const run = Effect.fnUntraced(function* (mode: '--check' | '--json=2') {
        const { code, stdout, stderr } = yield* Qpdf.run({ mode: 'Inspect', arguments: [`--password=${password}`, mode], input: bytes }).pipe(Effect.orDie);
        assert.strictEqual(code, 0, [...stdout, ...stderr].join('\n'));
        return stdout.join('\n');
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
