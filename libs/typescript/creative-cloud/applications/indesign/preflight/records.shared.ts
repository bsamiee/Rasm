import { Reference } from '@rasm/object-model/specifier';
import type indesign from 'adobe:indesign';
import { Schema } from 'effect';
import type { Fields } from '#/scripting/records.shared';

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
    targetObject: Reference,
    appliedProfile: Schema.OptionFromOptionalKey(Reference),
    aggregatedResults: Schema.Result(Schema.Array(Issue), Schema.Defect()),
} satisfies Fields<indesign.PreflightProcess>) {}
const PreflightRun = Schema.Struct({ targetObject: Reference, appliedProfile: Reference, aggregatedResults: Schema.Array(Issue) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Issue, PreflightProcess, PreflightRun };
