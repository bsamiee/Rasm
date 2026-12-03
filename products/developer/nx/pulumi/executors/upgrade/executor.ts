import { join } from 'node:path';
import { dried, Dry, executor } from '@rasm/nx/runtime';
import { newest } from '@rasm/nx/versioning';
import { Array, DateTime, Effect, FileSystem, flow, Option, Predicate, Record, Result, Schema, SemVer, Stream } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';
import { ASSETS, Manifest, RELEASE, TABLE } from '#/plugin';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REPOSITORIES = new URL('https://api.github.com/repos/');
const REGISTRY = 'registry.opentofu.org';

// --- [MODELS] --------------------------------------------------------------------------

const Upgrade = Dry.annotate({
    title: 'Upgrade',
    description: `Moves the version of each package ${TABLE} of the project's package.json names to the newest GitHub release of its Pulumi plugin, tag v<version> of pulumi/pulumi-<source>, and the provider version of each package whose parameters name a Terraform provider address, [<host>/]<namespace>/<type>, and its version to the newest version the provider registry of that host lists, ${REGISTRY} where the address names none, a prerelease counting where it names no commit build and was published at or after the pinned release where the source dates both, rewriting each version in place, and the URL and digest of each release asset ${ASSETS} names to the asset of the newest release of its GitHub repository holding one of that name with the version swapped; under a dry run prints each move and writes nothing`,
});
const Provider = Schema.Tuple([Schema.String.check(Schema.isPattern(/^(?:[^/]+\/)?[^/]+\/[^/]+$/u)), Schema.SemVerFromString]);
const Releases = Schema.Array(Schema.Struct({ tag_name: Schema.String, published_at: Schema.DateTimeUtcFromString, assets: Schema.Array(Schema.Struct({ name: Schema.String, browser_download_url: Schema.String, digest: Schema.NullOr(Schema.String) })) }));
const Discovery = Schema.Struct({ 'providers.v1': Schema.String });
const Versions = Schema.Struct({ versions: Schema.Array(Schema.Struct({ version: Schema.String, discovered: Schema.OptionFromOptionalKey(Schema.DateTimeUtcFromString) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const client = Effect.map(HttpClient.HttpClient, HttpClient.filterStatusOk);

const digests = (assets: (typeof Releases.Type)[number]['assets']) => Record.fromEntries(assets.flatMap(({ name, browser_download_url: url, digest }) => Array.fromNullishOr(digest).map((held) => [name, { url, digest: held }] as const)));

const versioned = (path: readonly (string | number)[]) => (to: { readonly version: SemVer.SemVer }) => Option.some([[path, SemVer.format(to.version)] as const]);

const located = (url: string) => Option.flatMap(Option.fromNullishOr(RELEASE.exec(url)?.groups), ({ repository = '', tag = '', asset = '' }) => Option.map(Result.getSuccess(SemVer.parse(tag.replace(/^v/u, ''))), (current) => ({ repository, current, asset })));

const relocated = (path: readonly string[], current: SemVer.SemVer, asset: string) => (to: { readonly version: SemVer.SemVer; readonly assets: ReturnType<typeof digests> }) =>
    Option.map(Record.get(to.assets, asset.replaceAll(SemVer.format(current), SemVer.format(to.version))), ({ url, digest }) => [[[...path, 'url'], url] as const, [[...path, 'digest'], digest] as const]);

const released = (repository: string) =>
    Stream.paginate(new URL(`${repository}/releases?per_page=100`, REPOSITORIES), (page) =>
        Effect.gen(function* () {
            const response = yield* Effect.flatMap(client, (http) => http.get(page));
            return [yield* HttpClientResponse.schemaBodyJson(Releases)(response), HttpClientResponse.link(response, 'next')] as const;
        }),
    ).pipe(
        Stream.runCollect,
        Effect.map((releases) => Array.filterMap(releases, ({ tag_name: tag, published_at: published, assets }) => Result.map(SemVer.parse(tag.replace(/^v/u, '')), (version) => ({ version, published, origin: `tag ${tag}, published ${DateTime.formatIso(published)}`, assets: digests(assets) })))),
    );

const provided = Effect.fnUntraced(function* (address: string) {
    const http = yield* client;
    const segments = address.split('/');
    const { host, path } = Predicate.isTupleOf(segments, 3) ? { host: segments[0], path: `${segments[1]}/${segments[2]}` } : { host: REGISTRY, path: address };
    const site = new URL(`https://${host}/`);
    const { 'providers.v1': providers } = yield* http.get(new URL('.well-known/terraform.json', site)).pipe(Effect.flatMap(HttpClientResponse.schemaBodyJson(Discovery)));
    const { versions } = yield* http.get(new URL(`${path}/versions`, new URL(providers, site))).pipe(Effect.flatMap(HttpClientResponse.schemaBodyJson(Versions)));
    return Array.filterMap(versions, ({ version, discovered }) =>
        Result.map(SemVer.parse(version), (parsed) => ({ version: parsed, assets: digests([]), published: Option.getOrUndefined(discovered), origin: Option.match(discovered, { onNone: () => host, onSome: (at) => `${host}, discovered ${DateTime.formatIso(at)}` }) })),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Upgrade, function* ({ dryRun }, context, { data: { root } }) {
    const [fs, dry] = yield* Effect.all([FileSystem.FileSystem, dried(dryRun)]);
    const file = join(root, 'package.json');
    const text = yield* fs.readFileString(join(context.root, file));
    const { nx } = yield* Schema.decodeEffect(Manifest)(text);
    const [keys, assets] = [TABLE.split('.'), ASSETS.split('.')];
    const pins = [
        ...Record.collect(nx?.metadata?.pulumi?.packages ?? {}, (name, { source, version, parameters }) => [
            ...SemVer.parse(version).pipe(
                Result.getSuccess,
                Option.map((current) => ({ name, subject: `pulumi/pulumi-${source}`, current, writes: versioned([...keys, name, 'version']), listed: released(`pulumi/pulumi-${source}`) })),
                Array.fromOption,
            ),
            ...Schema.decodeUnknownOption(Provider)(parameters).pipe(
                Option.map(([address, current]) => ({ name, subject: address, current, writes: versioned([...keys, name, 'parameters', 1]), listed: provided(address) })),
                Array.fromOption,
            ),
        ]).flat(),
        ...Record.collect(nx?.metadata?.pulumi?.assets ?? {}, (name, { url }) => Option.map(located(url), ({ repository, current, asset }) => ({ name, subject: `github.com/${repository}`, current, writes: relocated([...assets, name], current, asset), listed: released(repository) }))).flatMap(Array.fromOption),
    ];
    const [listings, failures] = yield* Effect.partition(Record.toEntries(Record.fromIterableWith(pins, ({ subject, listed }) => [subject, listed])), ([subject, listed]) => Effect.map(listed, (releases) => [subject, releases] as const), { concurrency: 'unbounded' }).pipe(Effect.provide(FetchHttpClient.layer));
    const releases = new Map(listings);
    const moves = Array.getSomes(pins.map((pin) => Option.map(newest(pin.current, (releases.get(pin.subject) ?? []).filter(flow(pin.writes, Option.isSome))), (to) => ({ ...pin, to }))));
    yield* Effect.forEach(moves, ({ name, subject, current, to }) => Effect.logInfo(`${name} ${subject} ${SemVer.format(current)} -> ${SemVer.format(to.version)} (${to.origin}) in ${file}`), { discard: true });
    yield* Effect.forEach(failures, (failure) => Effect.logError(failure), { discard: true });
    const edits = moves.flatMap(({ writes, to }) => Option.getOrElse(writes(to), Array.empty));
    const rewritten = applyEdits(
        text,
        edits.flatMap(([path, value]) => modify(text, [...path], value, {})),
    );
    yield* Effect.when(fs.writeFileString(join(context.root, file), rewritten), Effect.succeed(Array.isReadonlyArrayNonEmpty(edits) && !dry));
    return { success: failures.length === 0 };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Upgrade };
