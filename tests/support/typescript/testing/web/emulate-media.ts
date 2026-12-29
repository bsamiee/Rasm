import type { Page } from '@playwright/test';
import { Array, Cause, Effect, MutableRef, type Record, Struct } from 'effect';
import { commands, server } from 'vitest/browser';
import { nextFrame } from '#/web/next-frame';

// --- [VALUES] --------------------------------------------------------------------------

const queries = { colorScheme: (value) => `(prefers-color-scheme: ${value})`, contrast: (value) => `(prefers-contrast: ${value})`, forcedColors: (value) => `(forced-colors: ${value})`, media: (value) => value, reducedMotion: (value) => `(prefers-reduced-motion: ${value})` } satisfies Record.ReadonlyRecord<
    keyof MediaFeatures,
    (value: string) => string
>;

const emulated = MutableRef.make<PageMedia>({});

// --- [TYPES] ---------------------------------------------------------------------------

type PageMedia = NonNullable<Parameters<Page['emulateMedia']>[0]>;

type MediaFeatures = { readonly [Feature in keyof PageMedia]: NonNullable<PageMedia[Feature]> };

declare module 'vitest/browser' {
    interface BrowserCommands {
        readonly emulateMedia: (features: PageMedia) => Promise<void>;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const emulate = (features: PageMedia, lists: readonly MediaQueryList[], matches: boolean) =>
    Effect.promise(() => commands.emulateMedia(features)).pipe(
        Effect.andThen(Effect.repeat(nextFrame, { until: () => lists.every((list) => list.matches === matches), times: 300 })),
        Effect.andThen(nextFrame),
        Effect.andThen(
            Effect.suspend(() =>
                Effect.forEach(
                    lists.filter((list) => list.matches !== matches),
                    ({ media }) => Effect.fail(new Cause.UnknownError(media, `${server.browser} keeps its answer to ${media} under ${Struct.keys(features).join(', ')}`)),
                    { discard: true },
                ),
            ),
        ),
    );

const emulateMedia = Effect.fnUntraced(function* (features: MediaFeatures) {
    const held = MutableRef.get(emulated);
    const keys = Struct.keys(features);
    const before = { ...Struct.Record(keys, null), ...Struct.pick(held, keys) };
    const lists = keys.flatMap((feature) => Array.fromNullishOr(features[feature]).map((value) => matchMedia(queries[feature](value)))).filter(({ matches }) => !matches);
    yield* Effect.addFinalizer(() =>
        Effect.orDie(
            Effect.andThen(
                Effect.sync(() => MutableRef.set(emulated, held)),
                emulate(before, lists, false),
            ),
        ),
    );
    MutableRef.set(emulated, { ...held, ...features });
    yield* emulate(features, lists, true);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { emulateMedia };
