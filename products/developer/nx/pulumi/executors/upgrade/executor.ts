import { join, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { newestRelease } from '@rasm/nx/release/newest-release';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Console, DateTime, Effect, FileSystem, Record, Result, Schema, SemVer, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { PulumiProject } from '#/project';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ dryRun: executor.dryRun }).annotate({
    description: `Moves ${PulumiProject.file} package versions and nx.metadata.pulumi asset URLs with digests to the newest GitHub release, and Terraform provider versions to the newest their registry lists, prereleases counting unless they name a commit build or predate the pinned release`,
});

const Manifest = Schema.fromJsonString(PulumiProject.PackageJson);
const Pins = Schema.Record(Schema.String, Schema.Struct({ url: Schema.TemplateLiteralParser(['https://github.com/', Schema.String, Schema.Literals(['/releases/download/v', '/releases/download/']), Schema.String, '/', Schema.String]) }));
const Discovery = Schema.Struct({ 'providers.v1': Schema.String });
const Asset = Schema.Struct({ name: Schema.String, url: Schema.String, digest: Schema.String });
const ReleaseEntry = Schema.Struct({ version: Schema.String, discovered: Schema.optionalKey(Schema.DateTimeUtcFromString), assets: NxWorkspace.listOf(Asset) });
const Listing = Schema.Struct({ versions: Schema.Array(ReleaseEntry) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeProvider = Schema.decodeUnknownResult(Schema.Tuple([Schema.String.check(Schema.isPattern(/^(?:[^\/]+\/)?[^\/]+\/[^\/]+$/v)), Schema.String]));

const decodeReleases = Schema.decodeEffect(
    Schema.Struct({ ...ReleaseEntry.fields, discovered: Schema.DateTimeUtcFromString, assets: Schema.Array(Asset.pipe(Schema.encodeKeys({ url: 'browser_download_url' }))) }).pipe(Schema.encodeKeys({ version: 'tag_name', discovered: 'published_at' }), Schema.fromJsonString, Schema.Array),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradeExecutor = executor(Options, function* ({ dryRun }, { parallel, project, root }) {
    const [fs, http] = yield* Effect.all([FileSystem.FileSystem, Effect.map(HttpClient.HttpClient, HttpClient.filterStatusOk)]);
    const files = { project: posix.join(project.data.root, PulumiProject.file), manifest: posix.join(project.data.root, 'package.json') };
    const [{ packages }, { nx }] = yield* Effect.all([NxWorkspace.decodeFile(PulumiProject.Json, files.project, { root }), NxWorkspace.decodeFile(Manifest, files.manifest, { root })]);
    const assets = yield* NxWorkspace.decode<typeof Pins, unknown>(Pins, files.manifest)(nx.metadata.pulumi.assets);
    const github = [
        ...Record.collect(packages, (name, { source, version }) => ({ file: files.project, path: ['packages', name], from: version, subject: `pulumi/pulumi-${source}`, edits: (to: string) => [['version', to] as const] })),
        ...Record.collect(assets, (key, { url: [, subject, , from, , name] }) => ({
            file: files.manifest,
            path: ['nx', 'metadata', 'pulumi', 'assets', key],
            from,
            subject,
            edits: (to: string, releaseAssets: readonly (typeof Asset.Type)[]) => releaseAssets.filter((other) => other.name === name.replaceAll(from, to)).flatMap(({ url, digest }) => Record.toEntries({ url, digest })),
        })),
    ].map((pin) => ({
        ...pin,
        listing: runProcess(['gh', 'api', '--paginate', '--jq', '.[] | select(.draft | not) | (.assets |= map(select(.digest)))', `repos/${pin.subject}/releases?per_page=100`], { cwd: root }).pipe(
            Effect.flatMap(({ lines }) => decodeReleases(lines.filter(String.isNonEmpty))),
            Effect.map((entries) => entries.map((entry) => ({ ...entry, version: entry.version.replace(/^v/v, '') }))),
        ),
    }));
    const terraform = Record.collect(
        Record.filterMap(packages, ({ parameters }) => decodeProvider(parameters)),
        (name, [address, from]) => {
            const { host, pathname, href } = new URL(`https://${address.replace(/^[^\/]+\/[^\/]+$/v, 'registry.opentofu.org/$&')}`);
            const listing = http.get(new URL('/.well-known/terraform.json', href)).pipe(
                Effect.flatMap(HttpClientResponse.schemaBodyJson(Discovery)),
                Effect.map((services) => new URL(services['providers.v1'], href)),
                Effect.flatMap((service) => http.get(new URL(posix.join(service.pathname, pathname, 'versions'), service))),
                Effect.flatMap(HttpClientResponse.schemaBodyJson(Listing)),
                Effect.map(Struct.get('versions')),
            );
            return { file: files.project, path: ['packages', name, 'parameters'], from, subject: `${host}${pathname}`, listing, edits: (to: string) => [[1, to] as const] };
        },
    );
    const pins = Array.filterMap([...github, ...terraform], (pin) => Result.map(SemVer.parse(pin.from), (current) => ({ ...pin, current })));
    const sources = Record.fromIterableWith(pins, ({ subject, listing }) => [subject, listing]);
    const [listings, failures] = Record.separate(yield* Effect.all(sources, { mode: 'result', concurrency: parallel }));
    const moves = pins.flatMap(({ file, path, subject, from, current, edits }) => {
        const versions = listings[subject] ?? [];
        const releases = Array.filterMap(versions, (release) => Result.map(SemVer.parse(release.version), (version) => ({ version, published: release.discovered, edits: edits(release.version, release.assets) }))).filter((release) => release.edits.length > 0);
        return Array.fromOption(newestRelease(releases, current)).map((to) => ({ file, path, subject, from, ...to }));
    });
    yield* Effect.forEach(moves, ({ file, path, subject, from, version, published }) => Console.log([path.join('.'), subject, from, '->', SemVer.format(version), ...Array.fromNullishOr(published).map((date) => `published ${DateTime.formatIso(date)}`), 'in', file].join(' ')), { discard: true });
    yield* Effect.forEach(
        Record.toEntries(Array.groupBy(moves, Struct.get('file'))),
        ([file, changes]) => {
            const manifestPath = join(root, file);
            const edits = changes.flatMap<Parameters<typeof NxWorkspace.editJson>[1][number]>((move) => move.edits.map(([key, value]) => [[...move.path, key], value]));
            return fs.readFileString(manifestPath).pipe(Effect.flatMap((text) => fs.writeFileString(manifestPath, NxWorkspace.editJson(text, edits))));
        },
        { discard: true },
    ).pipe(Effect.when(Effect.succeed(!dryRun)));
    yield* Record.isEmptyRecord(failures) ? Effect.void : Effect.fail(Record.values(failures));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeExecutor };
