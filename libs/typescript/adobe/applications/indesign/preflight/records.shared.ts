import { Specifier } from '@rasm/object-model/specifier';
import type indesign from 'adobe:indesign';
import { Array, Option, Record, Result, Schema, String, Struct } from 'effect';
import type { Fields } from '#/scripting/fields.shared';

// --- [MODELS] --------------------------------------------------------------------------

class Issue extends Schema.Opaque<Issue>()(
    Schema.Struct({
        label: Schema.String,
        page: Schema.optionalKey(Schema.String),
        info: Schema.optionalKey(Schema.String),
        details: Schema.Record(Schema.String, Schema.String),
        rows: Schema.Array(Schema.suspend((): Schema.Codec<Issue> => Issue)),
    }),
) {}
class PreflightProcess extends Schema.TaggedClass<PreflightProcess, { readonly brand: unique symbol }>()('PreflightProcess', {
    targetObject: Specifier.Reference,
    appliedProfile: Schema.OptionFromOptionalKey(Specifier.Reference),
    aggregatedResults: Schema.Result(Schema.Array(Issue), Schema.Defect()),
} satisfies Fields<indesign.PreflightProcess>) {
    static readonly Run = Schema.Struct({ targetObject: Specifier.Reference, appliedProfile: Specifier.Reference, aggregatedResults: Schema.Array(Issue) });
    static readonly aggregated = (process: indesign.PreflightProcess) => Result.try(() => nest(process.aggregatedResults[2]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const nest = (rows: readonly indesign.PreflightAggregatedError[]): readonly Issue[] => {
    const heads = Array.filterMap(rows, (row, index) => (row[0] === rows[0]?.[0] ? Result.succeed({ row, index }) : Result.failVoid));
    return Array.map(heads, ({ row: [, label, page, , details], index }, position) => ({
        label,
        ...Record.getSomes({ page: Option.liftPredicate(page, String.isNonEmpty) }),
        details: Record.fromEntries(details),
        rows: nest(rows.slice(index + 1, Option.match(Array.get(heads, position + 1), { onNone: () => rows.length, onSome: Struct.get('index') }))),
    }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Issue, PreflightProcess };
