import { posix } from 'node:path';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Function, Match, flow, Order, Schema, SemVer, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [MODELS] --------------------------------------------------------------------------

const decodeIndex = Schema.decodeEffect(Schema.fromJsonString(Schema.TemplateLiteralParser(['sparse+', Schema.URLFromString])));

const decodeRelease = Schema.decodeResult(
    Schema.Struct({
        version: Schema.SemVerFromString,
        yanked: Schema.Boolean,
        published: Schema.optionalKey(Schema.DateTimeUtcFromString),
    }).pipe(Schema.encodeKeys({ version: 'vers', published: 'pubtime' }), Schema.fromJsonString),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readReleases = Effect.fnUntraced(function* (name: string, { registry, cwd }: { readonly registry?: string | undefined; readonly cwd: string }) {
    const index =
        registry === undefined
            ? new URL('https://index.crates.io/')
            : yield* run(['cargo', '-Zunstable-options', 'config', 'get', '--format', 'json-value', `registries.${registry}.index`], { cwd, env: { RUSTC_BOOTSTRAP: '1' } }).pipe(
                  Effect.map(Struct.get('stdout')),
                  Effect.flatMap(decodeIndex),
                  Effect.map(([, url]) => url),
              );
    const lower = name.toLowerCase();
    const shard = Match.value(lower.length).pipe(
        Match.when(
            (length) => length < 3,
            (length) => [`${length}`],
        ),
        Match.when(3, () => ['3', lower.slice(0, 1)]),
        Match.orElse(() => [lower.slice(0, 2), lower.slice(2, 4)]),
    );
    const response = yield* HttpClient.get(new URL(posix.join(index.pathname, ...shard, lower), index));
    const unlisted = Function.constant(Effect.succeed(''));
    const text = yield* HttpClientResponse.matchStatus(response, {
        404: unlisted,
        410: unlisted,
        451: unlisted,
        orElse: flow(HttpClientResponse.filterStatusOk, Effect.flatMap(Struct.get('text'))),
    });
    return Array.filterMap(String.split(text, '\n'), (row) => decodeRelease(row)).toSorted(Order.flip(Order.mapInput(SemVer.Order, Struct.get('version'))));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readReleases };
