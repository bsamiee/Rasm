import { join, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Release } from '@rasm/nx/release';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, DateTime, Effect, FileSystem, Record, Result, Schema, SemVer, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';
import { PulumiProject } from '#/project';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    dryRun: executor.dryRun,
}).annotate({
    description: `Moves ${PulumiProject.file} package versions and nx.metadata.pulumi asset URLs with digests to the newest GitHub release, and Terraform provider versions to the newest their registry lists, prereleases counting unless they name a commit build or predate the pinned release`,
});

const ManifestAssets = Schema.fromJsonString(
    Schema.Struct({
        nx: Schema.Struct({
            metadata: Schema.Struct({
                pulumi: Schema.Struct({
                    assets: Schema.Record(Schema.String, Schema.Struct({ url: Schema.TemplateLiteralParser(['https://github.com/', Schema.String, Schema.Literals(['/releases/download/v', '/releases/download/']), Schema.String, '/', Schema.String]) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
                }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
            }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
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

const upgrade = executor(Options, function* ({ dryRun }, { project, root }) {
    const [fs, http] = yield* Effect.all([FileSystem.FileSystem, Effect.map(HttpClient.HttpClient, HttpClient.filterStatusOk)]);
    const files = { project: posix.join(project.data.root, PulumiProject.file), manifest: posix.join(project.data.root, 'package.json') };
    const [{ packages }, { nx }] = yield* Effect.all([
        fs.readFileString(join(root, files.project)).pipe(
            Effect.flatMap(Schema.decodeEffect(PulumiProject.Document)),
            Effect.mapError((cause) => new Cause.UnknownError(cause, `${files.project} does not decode`)),
        ),
        fs.readFileString(join(root, files.manifest)).pipe(
            Effect.flatMap(Schema.decodeEffect(ManifestAssets)),
            Effect.mapError((cause) => new Cause.UnknownError(cause, `${files.manifest} does not decode`)),
        ),
    ]);
    const query = '{ versions: map(select(.draft | not) | { version: (.tag_name | ltrimstr("v")), discovered: .published_at, assets: [.assets[] | select(.digest) | { name, digest, url: .browser_download_url }] }) }';
    const github = [
        ...Record.collect(packages, (name, { source, version }) => ({ file: files.project, path: ['packages', name], from: version, subject: `pulumi/pulumi-${source}`, edits: (to: string) => [['version', to] as const] })),
        ...Record.collect(nx.metadata.pulumi.assets, (key, { url: [, subject, , from, , name] }) => ({
            file: files.manifest,
            path: ['nx', 'metadata', 'pulumi', 'assets', key],
            from,
            subject,
            edits: (to: string, found: readonly Asset[]) => found.filter((other) => other.name === name.replaceAll(from, to)).flatMap(({ url, digest }) => Record.toEntries({ url, digest })),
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
                Effect.map((services) => new URL(services['providers.v1'], href)),
                Effect.flatMap((service) => http.get(new URL(posix.join(service.pathname, pathname, 'versions'), service))),
                Effect.flatMap(HttpClientResponse.schemaBodyJson(Listing)),
                Effect.map(Array.of),
            );
            return { file: files.project, path: ['packages', name, 'parameters'], from, subject: `${host}${pathname}`, listing, edits: (to: string) => [[1, to] as const] };
        },
    );
    const pins = Array.filterMap([...github, ...terraform], (pin) => Result.map(SemVer.parse(pin.from), (current) => ({ ...pin, current })));
    const sources = Record.fromIterableWith(pins, ({ subject, listing }) => [subject, listing]);
    const [listings, failures] = Record.separate(yield* Effect.all(sources, { mode: 'result', concurrency: 16 }));
    const moves = pins.flatMap(({ file, path, subject, from, current, edits }) => {
        const versions = (listings[subject] ?? []).flatMap(Struct.get('versions'));
        const releases = Array.filterMap(versions, (release) => Result.map(SemVer.parse(release.version), (version) => ({ version, published: release.discovered, edits: edits(release.version, release.assets) }))).filter((release) => release.edits.length > 0);
        return Array.fromOption(Release.selectNewest(current, releases)).map((to) => ({ file, path, subject, from, ...to }));
    });
    yield* Effect.forEach(moves, ({ file, path, subject, from, version, published }) => Console.log([path.join('.'), subject, from, '->', SemVer.format(version), ...Array.fromNullishOr(published).map((at) => `published ${DateTime.formatIso(at)}`), 'in', file].join(' ')), { discard: true });
    yield* dryRun
        ? Effect.void
        : Effect.forEach(
              Record.toEntries(Array.groupBy(moves, Struct.get('file'))),
              ([file, changes]) =>
                  fs.readFileString(join(root, file)).pipe(
                      Effect.flatMap((text) =>
                          fs.writeFileString(
                              join(root, file),
                              changes.reduce((written, { path, edits }) => edits.reduce((current, [key, value]) => applyEdits(current, modify(current, [...path, key], value, {})), written), text),
                          ),
                      ),
                  ),
              { discard: true },
          );
    yield* Record.isEmptyRecord(failures) ? Effect.void : Effect.fail(Record.values(failures));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
