import { join } from 'node:path';
import { Dry } from '@rasm/nx/release';
import { dried, executor } from '@rasm/nx/runtime';
import { Array, Cause, DateTime, Effect, FileSystem, Match, Option, Order, Predicate, pipe, Record, Result, Schema, SemVer, Stream } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { Composer, CST, Parser, Scalar, YAMLMap, YAMLSeq } from 'yaml';
import { Manifest, TABLE } from '#/plugin';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PLUGINS = new URL('https://api.github.com/repos/pulumi/');
const REGISTRY = 'registry.opentofu.org';

// --- [MODELS] --------------------------------------------------------------------------

const Upgrade = Dry.annotate({
    title: 'Upgrade',
    description: `Moves the version of each package ${TABLE} of the project's package.json names to the newest GitHub release of its Pulumi plugin, tag v<version> of pulumi/pulumi-<source>, and the provider version of each package whose parameters name a Terraform provider address, [<host>/]<namespace>/<type>, and its version to the newest version the provider registry of that host lists, ${REGISTRY} where the address names none, prereleases included, among the releases published at or after the pinned one where the source dates them, rewriting each version in place; under a dry run prints each move and writes nothing`,
});
const Provider = Schema.Tuple([Schema.String.check(Schema.isPattern(/^(?:[^/]+\/)?[^/]+\/[^/]+$/u)), Schema.SemVerFromString]);
const Releases = Schema.Array(Schema.Struct({ tag_name: Schema.String, published_at: Schema.DateTimeUtcFromString }));
const Discovery = Schema.Struct({ 'providers.v1': Schema.String });
const Versions = Schema.Struct({ versions: Schema.Array(Schema.Struct({ version: Schema.String, discovered: Schema.OptionFromOptionalKey(Schema.DateTimeUtcFromString) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const byVersion = Order.mapInput(SemVer.Order, ({ version }: { readonly version: SemVer.SemVer }) => version);

const client = Effect.map(HttpClient.HttpClient, HttpClient.filterStatusOk);

const newest =
    <L extends { readonly version: SemVer.SemVer; readonly at: Option.Option<DateTime.Utc> }>(listed: readonly L[]) =>
    <P extends { readonly current: SemVer.SemVer }>(pin: P) => {
        const since = Option.flatMap(
            Array.findFirst(listed, ({ version }) => SemVer.equals(version, pin.current)),
            ({ at }) => at,
        );
        const later = listed.filter(({ version, at }) => SemVer.isGreaterThan(version, pin.current) && Option.match(Option.all([since, at]), { onNone: () => true, onSome: ([held, published]) => DateTime.isGreaterThanOrEqualTo(published, held) }));
        return Array.match(later, { onEmpty: Option.none, onNonEmpty: (held) => Option.some({ ...pin, to: Array.max(held, byVersion) }) });
    };

const released = (source: string) =>
    Stream.paginate(new URL(`pulumi-${source}/releases?per_page=100`, PLUGINS), (page) =>
        Effect.gen(function* () {
            const response = yield* Effect.flatMap(client, (http) => http.get(page));
            return [yield* HttpClientResponse.schemaBodyJson(Releases)(response), HttpClientResponse.link(response, 'next')] as const;
        }),
    ).pipe(
        Stream.runCollect,
        Effect.map((releases) => Array.filterMap(releases, ({ tag_name: tag, published_at: at }) => Result.map(SemVer.parse(tag.replace(/^v/u, '')), (version) => ({ version, at: Option.some(at), origin: `tag ${tag}, published ${DateTime.formatIso(at)}` })))),
    );

const provided = Effect.fnUntraced(function* (address: string) {
    const http = yield* client;
    const segments = address.split('/');
    const { host, path } = Predicate.isTupleOf(segments, 3) ? { host: segments[0], path: `${segments[1]}/${segments[2]}` } : { host: REGISTRY, path: address };
    const site = new URL(`https://${host}/`);
    const { 'providers.v1': providers } = yield* http.get(new URL('.well-known/terraform.json', site)).pipe(Effect.flatMap(HttpClientResponse.schemaBodyJson(Discovery)));
    const { versions } = yield* http.get(new URL(`${path}/versions`, new URL(providers, site))).pipe(Effect.flatMap(HttpClientResponse.schemaBodyJson(Versions)));
    return Array.filterMap(versions, ({ version, discovered }) => Result.map(SemVer.parse(version), (parsed) => ({ version: parsed, at: discovered, origin: Option.match(discovered, { onNone: () => host, onSome: (at) => `${host}, discovered ${DateTime.formatIso(at)}` }) })));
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
    const keys = TABLE.split('.');
    const pins = Record.collect(nx?.metadata?.pulumi?.packages ?? {}, (name, { source, version, parameters }) => [
        ...SemVer.parse(version).pipe(
            Result.getSuccess,
            Option.map((current) => ({ name, subject: source, current, path: [...keys, name, 'version'], listed: released(source) })),
            Array.fromOption,
        ),
        ...Schema.decodeUnknownOption(Provider)(parameters).pipe(
            Option.map(([address, current]) => ({ name, subject: address, current, path: [...keys, name, 'parameters', 1], listed: provided(address) })),
            Array.fromOption,
        ),
    ]).flat();
    const [found, failures] = yield* Effect.partition(Record.values(Array.groupBy(pins, ({ subject }) => subject)), (held) => Effect.map(Array.headNonEmpty(held).listed, (listed) => Array.getSomes(held.map(newest(listed)))), { concurrency: 'unbounded' }).pipe(Effect.provide(FetchHttpClient.layer));
    const moves = found.flat();
    yield* Effect.forEach(moves, ({ name, subject, current, to }) => Effect.logInfo(`${name} ${subject} ${SemVer.format(current)} -> ${SemVer.format(to.version)} (${to.origin}) in ${file}`), { discard: true });
    yield* Effect.forEach(failures, (failure) => Effect.logError(failure), { discard: true });
    const edits = yield* Effect.forEach(moves, ({ path, to }) =>
        Effect.map(
            Effect.fromOption(scalar(document.value, path), () => new Cause.NoSuchElementError(`${file} holds no scalar at ${path.join('.')}`)),
            (token) => [token, SemVer.format(to.version)] as const,
        ),
    );
    const written = Effect.forEach(edits, ([token, value]) => Effect.sync(() => CST.setScalarValue(token, value)), { discard: true }).pipe(Effect.andThen(() => fs.writeFileString(join(context.root, file), tokens.map((token) => CST.stringify(token)).join(''))));
    yield* Effect.when(written, Effect.succeed(Array.isReadonlyArrayNonEmpty(edits) && !dry));
    return { success: failures.length === 0 };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Upgrade };
