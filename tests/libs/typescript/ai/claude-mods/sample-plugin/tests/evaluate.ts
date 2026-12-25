import type { Engine } from 'claude-code/testing';
import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Call = Schema.fromJsonString(Schema.Struct({ operation: Schema.String, args: Schema.Array(Schema.Json) }));
const Outcome = Schema.fromJsonString(Schema.Union([Schema.Struct({ failure: Schema.Json }), Schema.Struct({ value: Schema.optionalKey(Schema.Json) })]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeCall = Schema.encodeSync(Call);
const decodeOutcome = Schema.decodeSync(Outcome);

const evaluate = async ($: Engine, operation: string, ...args: readonly Schema.Json[]) => {
    const { text = '' } = await $.command.run({ command: 'evaluate', args: encodeCall({ operation, args }), origin: { kind: 'composer' }, presentation: { isFullscreen: false, columns: 80 } });
    return decodeOutcome(text);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
