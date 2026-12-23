import { Array, Effect, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Finding } from '#/conformance/finding';
import { Kura } from '#/conformance/kura';

// --- [TYPES] ---------------------------------------------------------------------------

const Rest = [Schema.Record(Schema.String, Schema.Unknown)] as const;
const Condition = Schema.StructWithRest(Schema.Struct({ check: Schema.NonEmptyString, op: Schema.NonEmptyString }), Rest);

class PreflightProfile extends Schema.Opaque<PreflightProfile>()(
    Schema.StructWithRest(
        Schema.Struct({
            'kura-profile': Schema.Literal(1),
            name: Schema.optionalKey(Schema.String),
            description: Schema.optionalKey(Schema.String),
            variables: Schema.StructWithRest(Schema.Struct({ name: Schema.NonEmptyString }), Rest).pipe(Schema.Array, Schema.optionalKey),
            checks: Schema.StructWithRest(
                Schema.Struct({ name: Schema.NonEmptyString, severity: Schema.Literals(['info', 'warning', 'error']).transform(Finding.Severity.literals), all: Condition.pipe(Schema.Array, Schema.optionalKey), any: Schema.Struct({ all: Schema.Array(Condition) }).pipe(Schema.Array, Schema.optionalKey) }),
                Rest,
            ).pipe(Schema.Array, Schema.optionalKey),
            fixes: Schema.StructWithRest(Schema.Struct({ fix: Schema.NonEmptyString }), Rest).pipe(Schema.Array, Schema.optionalKey),
        }),
        Rest,
    ),
) {
    static readonly json = Schema.fromJsonString(this);
}

class PreflightReport extends Schema.Class<PreflightReport, { readonly brand: unique symbol }>('Report')({ profile: PreflightProfile, findings: Schema.Array(Finding) }) {
    passed(): boolean {
        return this.findings.every(({ severity }) => severity !== 'Error');
    }

    summary(): Record<(typeof Finding.Severity.literals)[number], number> {
        return Record.fromIterableWith(Finding.Severity.literals, (severity) => [severity, Array.countBy(this.findings, (finding) => finding.severity === severity)]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeProfile = Schema.encodeEffect(PreflightProfile.json);

const Preflight = {
    run: Effect.fn('Preflight.run')(function* (bytes: Uint8Array, profile: PreflightProfile, { pages, ...options }: { readonly variables?: Readonly<Record<string, string>>; readonly pages?: readonly number[]; readonly password?: string } = {}) {
        const kura = yield* Kura;
        const text = yield* encodeProfile(profile).pipe(Effect.orDie);
        const { findings } = yield* kura.check(bytes, Option.none(), { ...Struct.renameKeys(options, { variables: 'vars' }), profile: text });
        return PreflightReport.make({ profile, findings: UndefinedOr.match(pages, { onUndefined: () => findings, onDefined: (selected) => findings.filter((finding) => Array.isReadonlyArrayEmpty(finding.pages) || Array.isReadonlyArrayNonEmpty(Array.intersection(finding.pages, selected))) }) });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Preflight, PreflightProfile, PreflightReport };
