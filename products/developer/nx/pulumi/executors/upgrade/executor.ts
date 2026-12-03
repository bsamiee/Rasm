import { join } from 'node:path';
import { Dry, executor, spawned } from '@rasm/nx/runtime';
import { newest } from '@rasm/nx/versioning';
import { Array, Console, DateTime, Effect, FileSystem, Record, Result, Schema, SemVer, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';

// --- [MODELS] --------------------------------------------------------------------------

const Upgrade = Dry.annotate({
    title: 'Upgrade',
    description:
        "Moves what nx.metadata.pulumi of the project's package.json names to its newest release in place: the version of each package to a release of GitHub repository pulumi/pulumi-<source>, the Terraform provider version beside an address, [<host>/]<namespace>/<type>, in its parameters to one the provider registry of that host lists, registry.opentofu.org where the address names none, and the URL and digest of each asset to the asset of that name, its version swapped, of a release of its GitHub repository; a prerelease counts where it names no commit build and was published at or after the pinned release where the source dates both; under a dry run prints each move and writes nothing",
});
const Pinned = Schema.Struct({
    packages: Schema.Record(Schema.String, Schema.Struct({ source: Schema.String, version: Schema.String, parameters: Schema.optionalKey(Schema.Unknown) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    assets: Schema.Record(Schema.String, Schema.Struct({ url: Schema.TemplateLiteralParser(['https://github.com/', Schema.String, Schema.Literals(['/releases/download/v', '/releases/download/']), Schema.String, '/', Schema.String]) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});
const Manifest = Schema.fromJsonString(Schema.Struct({ nx: Schema.Struct({ metadata: Schema.Struct({ pulumi: Pinned }) }) }));
const Provider = Schema.Tuple([Schema.String.check(Schema.isPattern(/^(?:[^/]+\/)?[^/]+\/[^/]+$/u)), Schema.String]);
const Discovery = Schema.Struct({ 'providers.v1': Schema.String });
const Asset = Schema.Struct({ name: Schema.String, url: Schema.String, digest: Schema.String });
const Listing = Schema.Struct({ versions: Schema.Array(Schema.Struct({ version: Schema.String, discovered: Schema.optionalKey(Schema.DateTimeUtcFromString), assets: Schema.Array(Asset).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) })) });
const Pages = Listing.pipe(Schema.fromJsonString, Schema.Array);

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Upgrade, function* ({ dryRun }, { project, root }) {
    const fs = yield* FileSystem.FileSystem;
    const file = join(project.data.root, 'package.json');
    const { packages, assets } = (yield* Effect.flatMap(fs.readFileString(join(root, file)), Schema.decodeEffect(Manifest))).nx.metadata.pulumi;
    const http = yield* Effect.map(HttpClient.HttpClient, HttpClient.filterStatusOk).pipe(Effect.provide(FetchHttpClient.layer));
    const query = '{ versions: map(select(.draft | not) | { version: (.tag_name | ltrimstr("v")), discovered: .published_at, assets: [.assets[] | select(.digest) | { name, digest, url: .browser_download_url }] }) }';
    const hosted = [
        ...Record.collect(packages, (name, { source, version: from }) => ({ path: ['packages', name], from, subject: `pulumi/pulumi-${source}`, edits: (to: string) => [['version', to] as const] })),
        ...Record.collect(assets, (name, { url: [, subject, , from, , asset] }) => ({ path: ['assets', name], from, subject, edits: (to: string, held: readonly (typeof Asset.Type)[]) => held.filter((other) => other.name === asset.replaceAll(from, to)).flatMap(({ url, digest }) => Record.toEntries({ url, digest })) })),
    ].map((pin) => ({ ...pin, listed: Effect.flatMap(spawned(['gh', 'api', '--paginate', '--jq', query, `repos/${pin.subject}/releases?per_page=100`]), (pages) => Schema.decodeEffect(Pages)(pages.trim().split('\n'))) }));
    const providers = Record.filterMap(packages, ({ parameters }) => Schema.decodeUnknownResult(Provider)(parameters));
    const provided = Record.collect(providers, (name, [address, from]) => {
        const { host, pathname, href } = new URL(`https://${address.replace(/^[^/]+\/[^/]+$/u, 'registry.opentofu.org/$&')}`);
        const listed = http.get(new URL('/.well-known/terraform.json', href)).pipe(
            Effect.flatMap(HttpClientResponse.schemaBodyJson(Discovery)),
            Effect.flatMap((services) => http.get(new URL(`.${pathname}/versions`, new URL(services['providers.v1'], href)))),
            Effect.flatMap(HttpClientResponse.schemaBodyJson(Listing)),
            Effect.map(Array.of),
        );
        return { path: ['packages', name, 'parameters'], from, subject: `${host}${pathname}`, listed, edits: (to: string) => [[1, to] as const] };
    });
    const pins = Array.filterMap([...hosted, ...provided], (pin) => Result.map(SemVer.parse(pin.from), (current) => ({ ...pin, current })));
    const sources = Record.fromIterableWith(pins, ({ subject, listed }) => [subject, listed]);
    const [listings, failures] = Record.separate(yield* Effect.all(sources, { mode: 'result', concurrency: 'unbounded' }));
    const moves = pins.flatMap(({ path, subject, from, current, edits }) => {
        const releases = (listings[subject] ?? []).flatMap(Struct.get('versions'));
        const offered = Array.filterMap(releases, ({ version, discovered, assets: held }) => SemVer.parse(version).pipe(Result.bindTo('version'), Result.map(Struct.assign({ published: discovered, edits: edits(version, held) })))).filter((release) => release.edits.length > 0);
        return Array.fromOption(newest(current, offered)).map((to) => ({ path, subject, from, ...to }));
    });
    yield* Effect.forEach(moves, ({ path, subject, from, version, published }) => Console.log([path.join('.'), subject, from, '->', SemVer.format(version), ...Array.fromNullishOr(published).map((at) => `published ${DateTime.formatIso(at)}`), 'in', file].join(' ')), { discard: true });
    const text = yield* fs.readFileString(join(root, file));
    const edits = moves.flatMap(({ path, edits: values }) => values.flatMap(([key, value]) => modify(text, ['nx', 'metadata', 'pulumi', ...path, key], value, {})));
    yield* dryRun || edits.length === 0 ? Effect.void : fs.writeFileString(join(root, file), applyEdits(text, edits));
    yield* Record.isEmptyRecord(failures) ? Effect.void : Effect.fail(Object.values(failures));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
