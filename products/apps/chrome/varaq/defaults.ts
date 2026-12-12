import { Effect, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED = '#9580FF';
const ACCENT = '#9580FF';
const COLORS: { readonly seed: string; readonly accent: string } = { seed: SEED, accent: ACCENT };

// --- [COMPOSITION] ---------------------------------------------------------------------

const Defaults = {
    colors: COLORS,
    Colors: Schema.Struct({
        seed: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(SEED))),
        accent: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(ACCENT))),
    }),
    storage: { material: 'material', visits: 'visits' } as const,
    ports: { host: 'varaq-host', switcher: 'varaq-switcher', popup: 'varaq-popup' } as const,
    panelBlock: 209,
    armDelayMs: 80,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Defaults };
