import { join } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import { executor, spawn } from '@rasm/nx/runtime';
import { newest } from '@rasm/nx/versioning';
import { Array, Console, DateTime, Effect, FileSystem, Record, Result, Schema, SemVer, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';

// --- [MODELS] --------------------------------------------------------------------------

const Upgrade = Schema.Struct({ dryRun: Schema.Boolean.annotate({ description: 'Prints each move and writes nothing, as NX_DRY_RUN=true does' }).pipe(Schema.optionalKey) }).annotate({
    title: 'Upgrade',
    description:
        "Moves what nx.metadata.pulumi of the project's package.json names to its newest release in place: the version of each package to a release of GitHub repository pulumi/pulumi-<source>, the Terraform provider version beside an address, [<host>/]<namespace>/<type>, in its parameters to one the provider registry of that host lists, registry.opentofu.org where the address names none, and the URL and digest of each asset to the asset of that name, its version swapped, of a release of its GitHub repository; a prerelease counts where it names no commit build and was published at or after the pinned release where the source dates both; under a dry run prints each move and writes nothing",
});
const Pulumi = Schema.Struct({
    packages: Schema.Record(Schema.String, Schema.Struct({ source: Schema.String, version: Schema.String, parameters: Schema.optionalKey(Schema.Unknown) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    assets: Schema.Record(Schema.String, Schema.Struct({ url: Schema.TemplateLiteralParser(['https://github.com/', Schema.String, Schema.Literals(['/releases/download/v', '/releases/download/']), Schema.String, '/', Schema.String]) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});
const Provider = Schema.Tuple([Schema.String.check(Schema.isPattern(/^(?:[^/]+\/)?[^/]+\/[^/]+$/u)), Schema.String]);
const Discovery = Schema.Struct({ 'providers.v1': Schema.String });
const Asset = Schema.Struct({ name: Schema.String, url: Schema.String, digest: Schema.String });
const Listing = Schema.Struct({ versions: Schema.Array(Schema.Struct({ version: Schema.String, discovered: Schema.optionalKey(Schema.DateTimeUtcFromString), assets: Schema.Array(Asset).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) })) });
const Pages = Listing.pipe(Schema.fromJsonString, Schema.Array);

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Upgrade, function* ({ dryRun }, { project, root }) {
    const fs = yield* FileSystem.FileSystem;
    const file = join(project.data.root, 'package.json');
    const { packages, assets } = yield* Schema.decodeUnknownEffect(Pulumi)(readJsonFile<PackageJson>(join(root, file)).nx?.metadata?.['pulumi']);
    const http = yield* Effect.map(HttpClient.HttpClient, HttpClient.filterStatusOk).pipe(Effect.provide(FetchHttpClient.layer));
    const query = '{ versions: map(select(.draft | not) | { version: (.tag_name | ltrimstr("v")), discovered: .published_at, assets: [.assets[] | select(.digest) | { name, digest, url: .browser_download_url }] }) }';
    const github = [
        ...Record.collect(packages, (name, { source, version: from }) => ({ path: ['packages', name], from, subject: `pulumi/pulumi-${source}`, edits: (to: string) => [['version', to] as const] })),
        ...Record.collect(assets, (key, { url: [, subject, , from, , name] }) => ({ path: ['assets', key], from, subject, edits: (to: string, files: readonly (typeof Asset.Type)[]) => files.filter((other) => other.name === name.replaceAll(from, to)).flatMap(({ url, digest }) => Record.toEntries({ url, digest })) })),
    ].map((pin) => ({ ...pin, listing: Effect.flatMap(spawn(['gh', 'api', '--paginate', '--jq', query, `repos/${pin.subject}/releases?per_page=100`]), (pages) => Schema.decodeEffect(Pages)(pages.trim().split('\n'))) }));
    const providers = Record.filterMap(packages, ({ parameters }) => Schema.decodeUnknownResult(Provider)(parameters));
    const terraform = Record.collect(providers, (name, [address, from]) => {
        const { host, pathname, href } = new URL(`https://${address.replace(/^[^/]+\/[^/]+$/u, 'registry.opentofu.org/$&')}`);
        const listing = http.get(new URL('/.well-known/terraform.json', href)).pipe(
            Effect.flatMap(HttpClientResponse.schemaBodyJson(Discovery)),
            Effect.flatMap((services) => http.get(new URL(`.${pathname}/versions`, new URL(services['providers.v1'], href)))),
            Effect.flatMap(HttpClientResponse.schemaBodyJson(Listing)),
            Effect.map(Array.of),
        );
        return { path: ['packages', name, 'parameters'], from, subject: `${host}${pathname}`, listing, edits: (to: string) => [[1, to] as const] };
    });
    const pins = Array.filterMap([...github, ...terraform], (pin) => Result.map(SemVer.parse(pin.from), (current) => ({ ...pin, current })));
    const sources = Record.fromIterableWith(pins, ({ subject, listing }) => [subject, listing]);
    const [listings, failures] = Record.separate(yield* Effect.all(sources, { mode: 'result', concurrency: 'unbounded' }));
    const moves = pins.flatMap(({ path, subject, from, current, edits }) => {
        const versions = (listings[subject] ?? []).flatMap(Struct.get('versions'));
        const releases = Array.filterMap(versions, ({ version, discovered: published, assets: files }) => SemVer.parse(version).pipe(Result.bindTo('version'), Result.map(Struct.assign({ published, edits: edits(version, files) })))).filter((release) => release.edits.length > 0);
        return Array.fromOption(newest(current, releases)).map((to) => ({ path, subject, from, ...to }));
    });
    yield* Effect.forEach(moves, ({ path, subject, from, version, published }) => Console.log([path.join('.'), subject, from, '->', SemVer.format(version), ...Array.fromNullishOr(published).map((at) => `published ${DateTime.formatIso(at)}`), 'in', file].join(' ')), { discard: true });
    const text = yield* fs.readFileString(join(root, file));
    const edits = moves.flatMap(({ path, edits: values }) => values.flatMap(([key, value]) => modify(text, ['nx', 'metadata', 'pulumi', ...path, key], value, {})));
    yield* dryRun || edits.length === 0 ? Effect.void : fs.writeFileString(join(root, file), applyEdits(text, edits));
    yield* Record.isEmptyRecord(failures) ? Effect.void : Effect.fail(Object.values(failures));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
