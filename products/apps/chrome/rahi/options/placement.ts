import { ExtensionStorage } from '@rasm/web-extension/storage';
import { Effect, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const optionPlacement = new ExtensionStorage({ area: 'sync', schema: Schema.Struct({ placement: Schema.Literals(['end', 'beside']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('end' as const))) }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { optionPlacement };
