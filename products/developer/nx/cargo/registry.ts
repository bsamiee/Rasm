import { spawned } from '@rasm/nx/runtime';
import { Array, Cause, Effect, Function, Option, Order, Schema, SemVer, String } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CRATES_IO = { name: 'crates-io', source: 'registry+https://github.com/rust-lang/crates.io-index', index: 'https://index.crates.io' } as const;
const SHARDS: Readonly<Record<number, (name: string) => readonly string[]>> = { 1: () => ['1'], 2: () => ['2'], 3: (name) => ['3', name.slice(0, 1)] };
const SPARSE = 'sparse+';

// --- [MODELS] --------------------------------------------------------------------------

class Release extends Schema.Struct({ version: Schema.SemVerFromString, yanked: Schema.Boolean, published: Schema.DateTimeUtcFromString }).pipe(Schema.encodeKeys({ version: 'vers', published: 'pubtime' }), Schema.fromJsonString, Schema.Opaque<Release>()) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexed = Effect.fnUntraced(function* (name: string, { registry = CRATES_IO.name, cwd }: { readonly registry?: string | undefined; readonly cwd: string }) {
    const configured = spawned(['cargo', '-Zunstable-options', 'config', 'get', '--format', 'json-value', `registries.${registry}.index`], { cwd }).pipe(
        Effect.flatMap(Schema.decodeEffect(Schema.fromJsonString(Schema.String))),
        Effect.filterOrFail(String.startsWith(SPARSE), (index) => new Cause.UnknownError(index, `registry ${registry} serves the git index ${index}, and only a sparse index answers over HTTP`)),
        Effect.map((index) => index.slice(SPARSE.length).replace(/\/$/u, '')),
    );
    const index = registry === CRATES_IO.name ? CRATES_IO.index : yield* configured;
    const lower = name.toLowerCase();
    const shard = SHARDS[lower.length]?.(lower) ?? [lower.slice(0, 2), lower.slice(2, 4)];
    const response = yield* HttpClient.get([index, ...shard, lower].join('/'));
    const unlisted = Function.constant(Effect.succeed(''));
    const text = yield* HttpClientResponse.matchStatus(response, { 404: unlisted, 410: unlisted, 451: unlisted, orElse: (other) => Effect.flatMap(HttpClientResponse.filterStatusOk(other), (ok) => ok.text) });
    return Array.filterMap(String.split(text, '\n'), (row) => Schema.decodeResult(Release)(row));
}, Effect.provide(FetchHttpClient.layer));

const listed = (releases: readonly Release[], admitted: (version: SemVer.SemVer) => boolean = Function.constTrue) =>
    Option.map(
        Option.liftPredicate(
            releases.filter(({ yanked, version }) => !yanked && admitted(version)),
            Array.isReadonlyArrayNonEmpty<Release>,
        ),
        (held) =>
            Array.max(
                held,
                Order.mapInput(SemVer.Order, ({ version }: Release) => version),
            ).version,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { CRATES_IO, indexed, listed, Release };
