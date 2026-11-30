import { join } from 'node:path';
import { Dry } from '@rasm/nx/release';
import { dried, executor } from '@rasm/nx/runtime';
import { Array, Cause, DateTime, Effect, FileSystem, Match, Option, Order, Predicate, pipe, Record, Result, Schema, SemVer, Stream } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { Composer, CST, Parser, Scalar, YAMLMap, YAMLSeq } from 'yaml';
import { ASSETS, Manifest, RELEASE, TABLE } from '#/plugin';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REPOSITORIES = new URL('https://api.github.com/repos/');
const REGISTRY = 'registry.opentofu.org';

// --- [MODELS] --------------------------------------------------------------------------

const Upgrade = Dry.annotate({
    title: 'Upgrade',
    description: `Moves the version of each package ${TABLE} of the project's package.json names to the newest GitHub release of its Pulumi plugin, tag v<version> of pulumi/pulumi-<source>, and the provider version of each package whose parameters name a Terraform provider address, [<host>/]<namespace>/<type>, and its version to the newest version the provider registry of that host lists, ${REGISTRY} where the address names none, prereleases included, among the releases published at or after the pinned one where the source dates them, rewriting each version in place, and the URL and digest of each release asset ${ASSETS} names to the asset of the newest release of its GitHub repository holding one of that name with the version swapped; under a dry run prints each move and writes nothing`,
});
const Provider = Schema.Tuple([Schema.String.check(Schema.isPattern(/^(?:[^/]+\/)?[^/]+\/[^/]+$/u)), Schema.SemVerFromString]);
const Releases = Schema.Array(Schema.Struct({ tag_name: Schema.String, published_at: Schema.DateTimeUtcFromString, assets: Schema.Array(Schema.Struct({ name: Schema.String, digest: Schema.NullOr(Schema.String) })) }));
const Discovery = Schema.Struct({ 'providers.v1': Schema.String });
const Versions = Schema.Struct({ versions: Schema.Array(Schema.Struct({ version: Schema.String, discovered: Schema.OptionFromOptionalKey(Schema.DateTimeUtcFromString) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const byVersion = Order.mapInput(SemVer.Order, ({ version }: { readonly version: SemVer.SemVer }) => version);

const client = Effect.map(HttpClient.HttpClient, HttpClient.filterStatusOk);

const digests = (assets: readonly { readonly name: string; readonly digest: string | null }[]) => Record.fromEntries(assets.flatMap(({ name, digest }) => Array.fromNullishOr(digest).map((held) => [name, held] as const)));

const newest =
    <L extends { readonly version: SemVer.SemVer; readonly at: Option.Option<DateTime.Utc> }>(listed: readonly L[]) =>
    <P extends { readonly current: SemVer.SemVer; readonly writes: (to: L) => Option.Option<unknown> }>(pin: P) => {
        const since = Option.flatMap(
            Array.findFirst(listed, ({ version }) => SemVer.equals(version, pin.current)),
            ({ at }) => at,
        );
        const later = listed.filter((entry) => SemVer.isGreaterThan(entry.version, pin.current) && Option.isSome(pin.writes(entry)) && Option.match(Option.all([since, entry.at]), { onNone: () => true, onSome: ([held, published]) => DateTime.isGreaterThanOrEqualTo(published, held) }));
        return Array.match(later, { onEmpty: Option.none, onNonEmpty: (held) => Option.some({ ...pin, to: Array.max(held, byVersion) }) });
    };

const versioned = (path: readonly (string | number)[]) => (to: { readonly version: SemVer.SemVer }) => Option.some([[path, SemVer.format(to.version)] as const]);

const located = (url: string) => Option.flatMap(Option.fromNullishOr(RELEASE.exec(url)?.groups), ({ repository = '', tag = '', asset = '' }) => Option.map(Result.getSuccess(SemVer.parse(tag.replace(/^v/u, ''))), (current) => ({ repository, current, asset })));

const relocated = (path: readonly string[], repository: string, current: SemVer.SemVer, asset: string) => (to: { readonly version: SemVer.SemVer; readonly tag: string; readonly assets: Readonly<Record<string, string>> }) => {
    const renamed = asset.replaceAll(SemVer.format(current), SemVer.format(to.version));
    return Option.map(Record.get(to.assets, renamed), (digest) => [[[...path, 'url'], `https://github.com/${repository}/releases/download/${to.tag}/${renamed}`] as const, [[...path, 'digest'], digest] as const]);
};

const released = (repository: string) =>
    Stream.paginate(new URL(`${repository}/releases?per_page=100`, REPOSITORIES), (page) =>
        Effect.gen(function* () {
            const response = yield* Effect.flatMap(client, (http) => http.get(page));
            return [yield* HttpClientResponse.schemaBodyJson(Releases)(response), HttpClientResponse.link(response, 'next')] as const;
        }),
    ).pipe(
        Stream.runCollect,
        Effect.map((releases) => Array.filterMap(releases, ({ tag_name: tag, published_at: at, assets }) => Result.map(SemVer.parse(tag.replace(/^v/u, '')), (version) => ({ version, tag, at: Option.some(at), origin: `tag ${tag}, published ${DateTime.formatIso(at)}`, assets: digests(assets) })))),
    );

const provided = Effect.fnUntraced(function* (address: string) {
    const http = yield* client;
    const segments = address.split('/');
    const { host, path } = Predicate.isTupleOf(segments, 3) ? { host: segments[0], path: `${segments[1]}/${segments[2]}` } : { host: REGISTRY, path: address };
    const site = new URL(`https://${host}/`);
    const { 'providers.v1': providers } = yield* http.get(new URL('.well-known/terraform.json', site)).pipe(Effect.flatMap(HttpClientResponse.schemaBodyJson(Discovery)));
    const { versions } = yield* http.get(new URL(`${path}/versions`, new URL(providers, site))).pipe(Effect.flatMap(HttpClientResponse.schemaBodyJson(Versions)));
    return Array.filterMap(versions, ({ version, discovered }) =>
        Result.map(SemVer.parse(version), (parsed) => ({ version: parsed, tag: version, assets: Record.empty<string, string>(), at: discovered, origin: Option.match(discovered, { onNone: () => host, onSome: (at) => `${host}, discovered ${DateTime.formatIso(at)}` }) })),
    );
});

const scalar = (root: unknown, path: readonly (string | number)[]) =>
    pipe(
        path.reduce<unknown>(
            (node, key) =>
                Match.value(node).pipe(
                    Match.when(Match.instanceOf(YAMLMap), (map) => map.get(key)),
                    Match.when(Match.instanceOf(YAMLSeq), (seq) => (Predicate.isNumber(key) ? seq.at(key) : undefined)),
                    Match.orElse(() => undefined),
                ),
            root,
        ),
        Option.liftPredicate((node: unknown): node is Scalar => node instanceof Scalar),
        Option.flatMapNullishOr(({ srcToken }) => srcToken),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Upgrade, function* ({ dryRun }, context) {
    const [fs, dry] = yield* Effect.all([FileSystem.FileSystem, dried(dryRun)]);
    const { root } = (yield* Effect.flatMap(Effect.fromNullishOr(context.projectName), (project) => Effect.fromNullishOr(context.projectGraph.nodes[project]))).data;
    const file = join(root, 'package.json');
    const text = yield* fs.readFileString(join(context.root, file));
    const { nx } = yield* Schema.decodeEffect(Manifest)(text);
    const tokens = Array.fromIterable(new Parser().parse(text));
    const document = yield* Effect.fromOption(Array.head(Array.fromIterable(new Composer({ keepSourceTokens: true }).compose(tokens))));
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
        ...Record.collect(nx?.metadata?.pulumi?.assets ?? {}, (name, { url }) => Option.map(located(url), ({ repository, current, asset }) => ({ name, subject: `github.com/${repository}`, current, writes: relocated([...assets, name], repository, current, asset), listed: released(repository) }))).flatMap(
            Array.fromOption,
        ),
    ];
    const [found, failures] = yield* Effect.partition(Record.values(Array.groupBy(pins, ({ subject }) => subject)), (held) => Effect.map(Array.headNonEmpty(held).listed, (listed) => Array.getSomes(held.map(newest(listed)))), { concurrency: 'unbounded' }).pipe(Effect.provide(FetchHttpClient.layer));
    const moves = found.flat();
    yield* Effect.forEach(moves, ({ name, subject, current, to }) => Effect.logInfo(`${name} ${subject} ${SemVer.format(current)} -> ${SemVer.format(to.version)} (${to.origin}) in ${file}`), { discard: true });
    yield* Effect.forEach(failures, (failure) => Effect.logError(failure), { discard: true });
    const edits = yield* Effect.forEach(
        moves.flatMap(({ writes, to }) => Option.getOrElse(writes(to), Array.empty)),
        ([path, value]) =>
            Effect.map(
                Effect.fromOption(scalar(document.value, path), () => new Cause.NoSuchElementError(`${file} holds no scalar at ${path.join('.')}`)),
                (token) => [token, value] as const,
            ),
    );
    const written = Effect.forEach(edits, ([token, value]) => Effect.sync(() => CST.setScalarValue(token, value)), { discard: true }).pipe(Effect.andThen(() => fs.writeFileString(join(context.root, file), tokens.map((token) => CST.stringify(token)).join(''))));
    yield* Effect.when(written, Effect.succeed(Array.isReadonlyArrayNonEmpty(edits) && !dry));
    return { success: failures.length === 0 };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Upgrade };
