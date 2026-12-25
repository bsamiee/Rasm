import { ExtensionStorage } from '@rasm/web-extension/storage';
import { Effect, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const color = Schema.String.check(Schema.isPattern(/^#[\da-f]{6}$/iv)).pipe(Schema.withDecodingDefaultKey(Effect.succeed('#9580FF')));

const optionColors = new ExtensionStorage({ area: 'sync', schema: Schema.Struct({ seed: color, accent: color }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { optionColors };
