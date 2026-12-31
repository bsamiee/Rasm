import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Schema, Struct } from 'effect';
import type { Xml } from 'effect/encoding';
import { Xcconfig } from '#/xcconfig';

// --- [TYPES] ---------------------------------------------------------------------------

const Extra = Schema.Record(Schema.String, Schema.Unknown);
const TestTarget = Schema.declare(
    Schema.is(
        Schema.StructWithRest(
            Schema.Struct({ target: Schema.StructWithRest(Schema.Struct({ containerPath: Schema.String, identifier: Schema.String }), [Extra]), enabled: Schema.optionalKey(Schema.Boolean), selectedTests: Schema.optionalKey(Schema.Unknown), skippedTests: Schema.optionalKey(Schema.Unknown) }),
            [Extra],
        ),
    ),
);
const Coverage = Schema.optionalKey(Schema.Struct({ codeCoverage: Schema.optionalKey(Schema.Boolean) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, reference: string) => Xcconfig.locate(base, reference.replace(/^container:/v, ''));
const XcodeTestPlan = {
    Artifact: Schema.Struct(Struct.Record(['output', 'variable'], Schema.NonEmptyString)),
    decode: Schema.decodeUnknownEffect(Schema.Struct({ defaultOptions: Coverage, configurations: NxWorkspace.listOf(Schema.Struct({ options: Coverage })), testTargets: NxWorkspace.listOf(TestTarget) })),
    references: (base: string, references: readonly Xml.Element[]) => references.flatMap(({ attributes }) => Array.fromNullishOr(attributes['reference']).map((reference) => ({ file: locate(base, reference), default: attributes['default'] === 'YES' }))),
    targets: (base: string, rows: readonly (typeof TestTarget.Type)[]) =>
        rows.map((row) => {
            const partial = row.selectedTests !== undefined || row.skippedTests !== undefined;
            return { row, whole: row.enabled !== false && !partial, entry: { container: locate(base, row.target.containerPath), target: row.target.identifier, ...(partial && { partial }) } };
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { XcodeTestPlan };
