import { ExtensionStorage } from '@rasm/web-extension/storage';
import { Effect, Schema } from 'effect';
import manifest from '#/package.json' with { type: 'json' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const color = Schema.String.check(Schema.isPattern(/^#[\da-f]{6}$/iv)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(manifest.config.brand)));

const optionColors = new ExtensionStorage({ area: 'sync', schema: Schema.Struct({ seed: color, accent: color }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { optionColors };
