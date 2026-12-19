import { Effect, Record, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const colors = { seed: '#9580FF', accent: '#9580FF' } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Defaults = {
    colors,
    Colors: Schema.Struct(Record.map(colors, (fallback) => Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback))))),
    storage: { material: 'material', visits: 'visits' } as const,
    ports: { overlay: 'varaq-switcher', popup: 'varaq-popup' } as const,
    hostPort: 'varaq-host',
    panelBlock: 209,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Defaults };
