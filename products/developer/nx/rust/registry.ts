import { run } from '@rasm/process/run';
import { Array, Effect, Function, Match, flow, Order, Schema, SemVer, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';

// --- [MODELS] --------------------------------------------------------------------------

const Index = Schema.fromJsonString(Schema.String.check(Schema.isStartingWith('sparse+')));

const Release = Schema.Struct({
    version: Schema.SemVerFromString,
    yanked: Schema.Boolean,
    published: Schema.optionalKey(Schema.DateTimeUtcFromString),
}).pipe(Schema.encodeKeys({ version: 'vers', published: 'pubtime' }), Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readReleases = Effect.fnUntraced(function* (name: string, { registry, cwd }: { readonly registry?: string | undefined; readonly cwd: string }) {
    const index =
        registry === undefined ? 'sparse+https://index.crates.io/' : yield* run(['cargo', '-Zunstable-options', 'config', 'get', '--format', 'json-value', `registries.${registry}.index`], { cwd, env: { RUSTC_BOOTSTRAP: '1' } }).pipe(Effect.map(Struct.get('stdout')), Effect.flatMap(Schema.decodeEffect(Index)));
    const lower = name.toLowerCase();
    const shard = Match.value(lower.length).pipe(
        Match.when(
            (length) => length < 3,
            (length) => [length],
        ),
        Match.when(3, () => [3, lower.slice(0, 1)]),
        Match.orElse(() => [lower.slice(0, 2), lower.slice(2, 4)]),
    );
    const response = yield* HttpClient.get([index.replaceAll(/^sparse\+|\/+$/gu, ''), ...shard, lower].join('/'));
    const unlisted = Function.constant(Effect.succeed(''));
    const text = yield* HttpClientResponse.matchStatus(response, {
        404: unlisted,
        410: unlisted,
        451: unlisted,
        orElse: flow(HttpClientResponse.filterStatusOk, Effect.flatMap(Struct.get('text'))),
    });
    return Array.filterMap(String.split(text, '\n'), (row) => Schema.decodeResult(Release)(row)).toSorted(Order.flip(Order.mapInput(SemVer.Order, Struct.get('version'))));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readReleases };
