import { spawned } from '@rasm/nx/runtime';
import { Array, Effect, Function, Schema, SemVer, String } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CRATES_IO = { name: 'crates-io', source: 'registry+https://github.com/rust-lang/crates.io-index' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Index = Schema.fromJsonString(Schema.String.check(Schema.isStartingWith('sparse+')));
const Release = Schema.Struct({ version: Schema.SemVerFromString, yanked: Schema.Boolean, published: Schema.optionalKey(Schema.DateTimeUtcFromString) }).pipe(Schema.encodeKeys({ version: 'vers', published: 'pubtime' }), Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexed = Effect.fnUntraced(function* (name: string, { registry, cwd }: { readonly registry: string; readonly cwd: string }) {
    const index = registry === CRATES_IO.name ? 'sparse+https://index.crates.io/' : yield* Effect.flatMap(spawned(['cargo', '-Zunstable-options', 'config', 'get', '--format', 'json-value', `registries.${registry}.index`], { cwd }), Schema.decodeEffect(Index));
    const lower = name.toLowerCase();
    const shard = lower.length < 4 ? [lower.length, ...(lower.length === 3 ? [lower.slice(0, 1)] : [])] : [lower.slice(0, 2), lower.slice(2, 4)];
    const response = yield* HttpClient.get(new URL([...shard, lower].join('/'), index.replace('sparse+', '')));
    const unlisted = Function.constant(Effect.succeed(''));
    const text = yield* HttpClientResponse.matchStatus(response, { 404: unlisted, 410: unlisted, 451: unlisted, orElse: (other) => Effect.flatMap(HttpClientResponse.filterStatusOk(other), (ok) => ok.text) });
    return Array.filterMap(String.split(text, '\n'), (row) => Schema.decodeResult(Release)(row)).toSorted(({ version: left }, { version: right }) => SemVer.Order(right, left));
}, Effect.provide(FetchHttpClient.layer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { CRATES_IO, indexed };
