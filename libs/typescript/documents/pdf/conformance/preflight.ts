import { Array, Effect, Option, Record, Schema, Struct } from 'effect';
import { Finding } from '#/conformance/finding';
import { Kura } from '#/conformance/kura';

// --- [MODELS] --------------------------------------------------------------------------

const Rest = [Schema.Record(Schema.String, Schema.Unknown)] as const;
const Condition = Schema.StructWithRest(Schema.Struct({ check: Schema.NonEmptyString, op: Schema.NonEmptyString }), Rest);

class Profile extends Schema.Opaque<Profile>()(
    Schema.StructWithRest(
        Schema.Struct({
            'kura-profile': Schema.Literal(1),
            name: Schema.optionalKey(Schema.String),
            description: Schema.optionalKey(Schema.String),
            variables: Schema.StructWithRest(Schema.Struct({ name: Schema.NonEmptyString }), Rest).pipe(Schema.Array, Schema.optionalKey),
            checks: Schema.StructWithRest(
                Schema.Struct({
                    name: Schema.NonEmptyString,
                    severity: Schema.Literals(['info', 'warning', 'error']).transform(Finding.Severity.literals),
                    all: Condition.pipe(Schema.Array, Schema.optionalKey),
                    any: Schema.Struct({ all: Schema.Array(Condition) }).pipe(Schema.Array, Schema.optionalKey),
                }),
                Rest,
            ).pipe(Schema.Array, Schema.optionalKey),
            fixes: Schema.StructWithRest(Schema.Struct({ fix: Schema.NonEmptyString }), Rest).pipe(Schema.Array, Schema.optionalKey),
        }),
        Rest,
    ),
) {
    static readonly json = Schema.fromJsonString(this);
}

class Report extends Schema.Class<Report, { readonly brand: unique symbol }>('Report')({ profile: Profile, findings: Schema.Array(Finding) }) {
    passed(): boolean {
        return this.findings.every(({ severity }) => severity !== 'Error');
    }

    summary(): Record<(typeof Finding.Severity.literals)[number], number> {
        return Record.fromIterableWith(Finding.Severity.literals, (severity) => [severity, Array.countBy(this.findings, (finding) => finding.severity === severity)]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = Effect.fn('Preflight.run')(function* (bytes: Uint8Array, profile: Profile, { pages, ...options }: { readonly variables?: Readonly<Record<string, string>>; readonly pages?: readonly number[]; readonly password?: string } = {}) {
    const kura = yield* Kura;
    const text = yield* Schema.encodeEffect(Profile.json)(profile).pipe(Effect.orDie);
    const { findings } = yield* kura.check(bytes, Option.none(), { ...Struct.renameKeys(options, { variables: 'vars' }), profile: text });
    return Report.make({
        profile,
        findings: Option.match(Option.fromUndefinedOr(pages), {
            onNone: () => findings,
            onSome: (selected) => findings.filter((finding) => Array.isReadonlyArrayEmpty(finding.pages) || Array.isReadonlyArrayNonEmpty(Array.intersection(finding.pages, selected))),
        }),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Preflight = { Profile, Report, run } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Preflight };
