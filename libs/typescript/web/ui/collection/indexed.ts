import { Array, Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const decode = Schema.decodeOption(Schema.NumberFromString.check(Schema.isInt()));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Indexed = {
    decode,
    entries: <Entry extends { readonly value: unknown }>(items: readonly Entry[]) => items.map((entry, position) => ({ ...entry, key: `${position}` })),
    resolve: <Entry extends { readonly value: unknown }>(items: readonly Entry[], key: string): Option.Option<Entry['value']> =>
        decode(key).pipe(
            Option.flatMap((position) => Array.get(items, position)),
            Option.map((entry) => entry.value),
        ),
    findKey: <A>(items: readonly { readonly value: A }[], equivalent: (self: A, that: A) => boolean, chosen: A | null): string | null =>
        Option.fromNullOr(chosen).pipe(
            Option.flatMap((current) => Array.findFirstIndex(items, (entry) => equivalent(entry.value, current))),
            Option.map((position) => `${position}`),
            Option.getOrNull,
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Indexed };
