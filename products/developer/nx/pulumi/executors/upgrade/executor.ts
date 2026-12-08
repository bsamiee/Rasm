import { join, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { newest } from '@rasm/nx/newest';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, DateTime, Effect, FileSystem, Option, Record, Result, Schema, SemVer, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
}).annotate({
    description: 'Moves nx.metadata.pulumi package versions and asset URLs with digests to the newest GitHub release, and Terraform provider versions to the newest their registry lists, prereleases counting unless they name a commit build or predate the pinned release',
});

const PulumiMetadata = Schema.Struct({
    packages: Schema.Record(Schema.String, Schema.Struct({ source: Schema.String, version: Schema.String, parameters: Schema.optionalKey(Schema.Unknown) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    assets: Schema.Record(Schema.String, Schema.Struct({ url: Schema.TemplateLiteralParser(['https://github.com/', Schema.String, Schema.Literals(['/releases/download/v', '/releases/download/']), Schema.String, '/', Schema.String]) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

const ManifestMetadata = Schema.fromJsonString(
    Schema.Struct({
        nx: Schema.optionalKey(
            Schema.Struct({
                metadata: Schema.optionalKey(Schema.Struct({ pulumi: Schema.optionalKey(PulumiMetadata) })),
            }),
        ),
    }),
);

const Provider = Schema.Tuple([Schema.String.check(Schema.isPattern(/^(?:[^/]+\/)?[^/]+\/[^/]+$/u)), Schema.String]);
const Discovery = Schema.Struct({ 'providers.v1': Schema.String });
class Asset extends Schema.Opaque<Asset>()(Schema.Struct({ name: Schema.String, url: Schema.String, digest: Schema.String })) {}
const Listing = Schema.Struct({
    versions: Schema.Array(
        Schema.Struct({
            version: Schema.String,
            discovered: Schema.optionalKey(Schema.DateTimeUtcFromString),
            assets: Schema.Array(Asset).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        }),
    ),
});
const Pages = Listing.pipe(Schema.fromJsonString, Schema.Array);

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradePulumi = executor(Options, function* ({ dryRun }, { project, root }) {
    const fs = yield* FileSystem.FileSystem;
    const file = posix.join(project.data.root, 'package.json');
    const initialText = yield* fs.readFileString(join(root, file));
    const parsed = yield* Schema.decodeEffect(ManifestMetadata)(initialText).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));
    const { packages, assets } = parsed.nx?.metadata?.pulumi ?? { packages: {}, assets: {} };
    const http = yield* Effect.map(HttpClient.HttpClient, HttpClient.filterStatusOk);
    const query = '{ versions: map(select(.draft | not) | { version: (.tag_name | ltrimstr("v")), discovered: .published_at, assets: [.assets[] | select(.digest) | { name, digest, url: .browser_download_url }] }) }';
    const github = [
        ...Record.collect(packages, (name, { source, version }) => ({ path: ['packages', name], from: version, subject: `pulumi/pulumi-${source}`, edits: (to: string) => [['version', to] as const] })),
        ...Record.collect(assets, (key, { url: [, subject, , from, , name] }) => ({
            path: ['assets', key],
            from,
            subject,
            edits: (to: string, files: readonly Asset[]) => files.filter((other) => other.name === name.replaceAll(from, to)).flatMap(({ url, digest }) => Record.toEntries({ url, digest })),
        })),
    ].map((pin) => ({
        ...pin,
        listing: run(['gh', 'api', '--paginate', '--jq', query, `repos/${pin.subject}/releases?per_page=100`], { cwd: root }).pipe(
            Effect.map(Struct.get('stdout')),
            Effect.flatMap((pages) => Schema.decodeEffect(Pages)(String.split(pages.trim(), '\n').filter(String.isNonEmpty))),
        ),
    }));
    const terraform = Record.collect(
        Record.filterMap(packages, ({ parameters }) => Schema.decodeUnknownResult(Provider)(parameters)),
        (name, [address, from]) => {
            const { host, pathname, href } = new URL(`https://${address.replace(/^[^/]+\/[^/]+$/u, 'registry.opentofu.org/$&')}`);
            const listing = http.get(new URL('/.well-known/terraform.json', href)).pipe(
                Effect.flatMap(HttpClientResponse.schemaBodyJson(Discovery)),
                Effect.flatMap((services) => {
                    const serviceBase = new URL(services['providers.v1'].endsWith('/') ? services['providers.v1'] : `${services['providers.v1']}/`, href);
                    return http.get(new URL(`${pathname.replace(/^\//u, '')}/versions`, serviceBase));
                }),
                Effect.flatMap(HttpClientResponse.schemaBodyJson(Listing)),
                Effect.map(Array.of),
            );
            return { path: ['packages', name, 'parameters'], from, subject: `${host}${pathname}`, listing, edits: (to: string) => [[1, to] as const] };
        },
    );
    const pins = Array.filterMap([...github, ...terraform], (pin) => Result.map(SemVer.parse(pin.from), (current) => ({ ...pin, current })));
    const sources = Record.fromIterableWith(pins, ({ subject, listing }) => [subject, listing]);
    const [listings, failures] = Record.separate(yield* Effect.all(sources, { mode: 'result', concurrency: 16 }));
    const moves = pins.flatMap(({ path, subject, from, current, edits }) => {
        const versions = (listings[subject] ?? []).flatMap(Struct.get('versions'));
        const releases = Array.filterMap(versions, (release) => Result.map(SemVer.parse(release.version), (version) => ({ version, published: release.discovered, edits: edits(release.version, release.assets) }))).filter((release) => release.edits.length > 0);
        return Array.fromOption(newest(current, releases)).map((to) => ({ path, subject, from, ...to }));
    });
    yield* Effect.forEach(moves, ({ path, subject, from, version, published }) => Console.log([path.join('.'), subject, from, '->', SemVer.format(version), ...Array.fromNullishOr(published).map((at) => `published ${DateTime.formatIso(at)}`), 'in', file].join(' ')), { discard: true });
    const held = yield* Effect.when(fs.readFileString(join(root, file)), Effect.succeed(!dryRun && Array.isReadonlyArrayNonEmpty(moves)));
    yield* held.pipe(
        Option.map((text) =>
            fs.writeFileString(
                join(root, file),
                moves.reduce((written, { path, edits }) => edits.reduce((current, [key, value]) => applyEdits(current, modify(current, ['nx', 'metadata', 'pulumi', ...path, key], value, {})), written), text),
            ),
        ),
        Effect.transposeOption,
    );
    yield* Effect.when(Effect.fail(Record.values(failures)), Effect.succeed(!Record.isEmptyRecord(failures)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradePulumi };
