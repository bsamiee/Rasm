import { createRequire } from 'node:module';
import { join } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import { getCatalogManager } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Boolean, Cause, Console, DateTime, Effect, FileSystem, Filter, Match, Option, Order, Predicate, Record, Result, Schema, SemVer } from 'effect';
import npa from 'npm-package-arg';
import { fetchRegistryMetadata } from 'nx/src/utils/min-release-age/packument';
import { packageRegistryView, parseRegistryViewJson } from 'nx/src/utils/package-manager';
import { CST, Parser } from 'yaml';

// --- [TYPES] ---------------------------------------------------------------------------

interface Pin {
    readonly file: string;
    readonly tokens: readonly CST.Token[];
    readonly name: string;
    readonly token: CST.Token;
    readonly registry: string;
    readonly version: SemVer.SemVer;
    readonly spelled: string;
}
type Bounds = Record.ReadonlyRecord<string, readonly (readonly [tag: string, version: string])[]>;

// --- [MODELS] --------------------------------------------------------------------------

const Releases = Schema.Struct({ distTags: Schema.Record(Schema.String, Schema.String), time: Schema.Record(Schema.String, Schema.DateTimeUtcFromString) });
const Release = Schema.Struct({ deprecated: Schema.optionalKey(Schema.String), dependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.optionalKey) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (map: CST.Token | undefined) => {
    const items: readonly CST.CollectionItem[] = CST.isCollection(map) ? map.items : [];
    return items.flatMap(({ key, value }) => (value === undefined ? [] : Array.fromNullishOr(CST.resolveAsScalar(key)).map(({ value: name }) => ({ name, token: value }))));
};

const select = (token: CST.Token | undefined): readonly { readonly name: string; readonly token: CST.Token }[] =>
    token?.type === 'document'
        ? select(token.value)
        : read(token).flatMap((section) =>
              Match.value(section.name).pipe(
                  Match.whenOr('catalog', 'dependencies', 'devDependencies', 'optionalDependencies', () => read(section.token)),
                  Match.when('catalogs', () => read(section.token).flatMap((catalog) => read(catalog.token))),
                  Match.when('workspaces', () => select(section.token)),
                  Match.orElse(() => []),
              ),
          );

const unanswered = (subject: string) => (cause: unknown) => new Cause.UnknownError(cause, `${subject}: no releases read from its registry`);

const releases = (registry: string) => Effect.tryPromise({ try: () => fetchRegistryMetadata(registry), catch: unanswered(registry) }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Releases)));

const manifest = (registry: string, version: string) => Effect.tryPromise({ try: () => packageRegistryView(registry, version, ['deprecated', 'dependencies', 'version', '--json']), catch: unanswered(`${registry}@${version}`) }).pipe(Effect.map(parseRegistryViewJson), Effect.flatMap(Schema.decodeUnknownEffect(Release)));

const siblings = (dependencies: Record.ReadonlyRecord<string, string>, seen: ReadonlySet<string>) =>
    Record.toEntries(dependencies).flatMap(([name, spec]) => {
        const parsed = npa.resolve(name, spec);
        const { type, name: registry, fetchSpec: version } = parsed.type === 'alias' ? parsed.subSpec : parsed;
        return type === 'version' && registry !== null && version !== null && !seen.has(registry) ? [{ registry, version, seen: new Set([...seen, registry]) }] : [];
    });

const complete = (dependencies: Record.ReadonlyRecord<string, string>, seen: ReadonlySet<string>): Effect.Effect<boolean, Cause.UnknownError | Schema.SchemaError> => Effect.map(Effect.forEach(siblings(dependencies, seen), released, { concurrency: 'unbounded' }), Boolean.every);

const released = Effect.fnUntraced(function* ({ registry, version, seen }: { readonly registry: string; readonly version: string; readonly seen: ReadonlySet<string> }) {
    const { time } = yield* releases(registry);
    return Record.has(time, version) && (yield* complete((yield* manifest(registry, version)).dependencies ?? {}, seen));
});

const installable = Effect.fnUntraced(function* (registry: string, version: string) {
    const { deprecated, dependencies = {} } = yield* manifest(registry, version);
    return deprecated === undefined && (yield* complete(dependencies, new Set([registry])));
});

const ranked = Order.mapInput(Order.Tuple([SemVer.Order, Boolean.Order, DateTime.Order]), ({ version, published }: { readonly version: SemVer.SemVer; readonly published: DateTime.Utc }) => [SemVer.release(version), !SemVer.isPrerelease(version), published] as const);

const newest = Effect.fnUntraced(function* ({ name, registry, version }: Pin, bounds: Bounds) {
    const { distTags, time } = yield* releases(registry);
    const pin = { version, published: time[SemVer.format(version)] ?? DateTime.makeUnsafe(0) };
    const heads = (bounds[name] ?? Record.toEntries(distTags)).flatMap(([tag, text]) => Option.toArray(Option.all({ tag: Option.some(tag), version: Result.getSuccess(SemVer.parse(text)), published: Record.get(time, text) })));
    const newer = heads.filter((head) => ranked(head, pin) > 0 && DateTime.isGreaterThanOrEqualTo(head.published, pin.published)).toSorted(Order.flip(ranked));
    return yield* Effect.findFirst(newer, (head) => installable(registry, SemVer.format(head.version)));
});

const advance = Effect.fnUntraced(function* (pins: readonly Pin[], bounds: Bounds, { root, dryRun }: { readonly root: string; readonly dryRun: boolean }) {
    const fs = yield* FileSystem.FileSystem;
    const [moved, failures] = yield* Effect.partition(Record.values(Array.groupBy(pins, ({ name, spelled, version }) => `${name}@${spelled}${SemVer.format(version)}`)), (group) => Effect.map(newest(Array.headNonEmpty(group), bounds), (head) => Array.cartesian(group, Option.toArray(head))), { concurrency: 16 });
    const moves = moved.flat();
    yield* Effect.forEach(moves, ([{ file, name, version }, head]) => Console.log(`${name} ${SemVer.format(version)} -> ${SemVer.format(head.version)} (${head.tag}, published ${DateTime.formatIso(head.published)}) in ${file}`), { discard: true });
    yield* Effect.forEach(moves, ([{ token, spelled }, head]) => Effect.sync(() => CST.setScalarValue(token, `${spelled}${SemVer.format(head.version)}`)), { discard: true });
    const written = dryRun ? [] : moves.map(([pin]) => pin);
    yield* Effect.forEach(new Map(written.map(({ file, tokens }) => [file, tokens] as const)), ([file, tokens]) => fs.writeFileString(join(root, file), tokens.map((token) => CST.stringify(token)).join('')), { discard: true });
    return { written, failures };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgradeTypescript = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        lock: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Commands run in order from the workspace root once a pin moves' }),
        supported: Schema.Record(Schema.String, Schema.Struct({ package: Schema.String, file: Schema.String, path: Schema.Array(Schema.String) }))
            .annotate({ description: 'Pinned names limited to versions that a JSON file of an installed package, or of its optional dependency, holds as keys at path', default: {} })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
        unscripted: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Flags each lock command takes to install without lifecycle scripts', default: [] }),
        pending: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array, Schema.optionalKey).annotate({ description: 'Commands run in order from the workspace root after the lock commands to build what an install without lifecycle scripts skipped', default: [] }),
    }).annotate({
        description:
            'Moves exact versions in catalogs and package manifests, npm: aliases included, to the highest undeprecated dist-tag head or supported version published since with every exactly pinned dependency published, stable before prerelease, installs without scripts once a package holding supported versions moves, moves supported-limited names against the installed packages, then runs the lock commands and the commands building what the unscripted install skipped',
    }),
    function* ({ dryRun, lock, supported, unscripted = [], pending = [] }, { root, projectsConfigurations }) {
        const fs = yield* FileSystem.FileSystem;
        const installed = Effect.all(
            Record.map(
                supported,
                Effect.fnUntraced(function* ({ package: owner, file, path }) {
                    const document = yield* Effect.try({
                        try: () => {
                            const { resolve } = createRequire(createRequire(join(root, 'package.json')).resolve(`${owner}/package.json`));
                            const { optionalDependencies = {} } = readJsonFile<{ readonly optionalDependencies?: Record.ReadonlyRecord<string, unknown> }>(resolve('./package.json'));
                            const held = Array.filterMap(
                                [`./${file}`, ...Record.keys(optionalDependencies).map((name) => `${name}/${file}`)],
                                Filter.try((specifier) => resolve(specifier)),
                            );
                            return readJsonFile<object>(Array.getUnsafe(held, 0));
                        },
                        catch: (cause) => new Cause.UnknownError(cause, `${owner} and its installed optional dependencies hold no ${file}`),
                    });
                    const listing = path.reduce<unknown>((node, key) => (Predicate.hasProperty(node, key) ? node[key] : undefined), document);
                    return Predicate.isObject(listing) ? Record.keys(listing).map((version) => [owner, version] as const) : yield* new Cause.UnknownError(document, `${file} of ${owner} holds no object at ${path.join('.')}`);
                }),
            ),
        );
        const files = yield* Effect.filter(Array.dedupe([...(getCatalogManager(root)?.getCatalogDefinitionFilePaths() ?? []), ...Record.values(projectsConfigurations.projects).map((project) => join(project.root, 'package.json'))]), (file) => fs.exists(join(root, file)), { concurrency: 'unbounded' });
        const opened = yield* Effect.forEach(files, (file) => Effect.map(fs.readFileString(join(root, file)), (text) => ({ file, tokens: [...new Parser().parse(text)] })), { concurrency: 'unbounded' });
        const rows = opened.flatMap(({ file, tokens }) => tokens.flatMap(select).map((row) => ({ file, tokens, ...row })));
        const pinned = rows.flatMap(({ name, token, ...row }) =>
            Option.toArray(
                Option.gen(function* () {
                    const { value: spec } = yield* Option.fromNullishOr(CST.resolveAsScalar(token));
                    const parsed = yield* Option.liftThrowable(npa.resolve)(name, spec);
                    const target = parsed.type === 'alias' ? parsed.subSpec : parsed;
                    const { registry, text } = yield* Option.all({ registry: Option.fromNullishOr(target.name), text: Option.fromNullishOr(target.fetchSpec) });
                    const version = yield* Result.getSuccess(SemVer.parse(text));
                    return { ...row, name, token, registry, version, spelled: parsed === target ? '' : `npm:${registry}@` };
                }),
            ),
        );
        const executeCommands = (commands: readonly Array.NonEmptyReadonlyArray<string>[], flags: readonly string[]) => Effect.forEach(commands, (argv) => run(Array.appendAll(argv, flags), { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        const owners = new Set(Record.values(supported).map(({ package: owner }) => owner));
        const [limited, free] = Array.partition(pinned, (row) => (Record.has(supported, row.name) ? Result.succeed(row) : Result.fail(row)));
        const freed = yield* advance(free, {}, { root, dryRun });
        const staged = Array.isReadonlyArrayNonEmpty(limited) && freed.written.some(({ name }) => owners.has(name));
        yield* staged ? executeCommands(lock, unscripted) : Effect.void;
        const held = yield* advance(limited, yield* installed, { root, dryRun });
        yield* freed.written.length + held.written.length === 0 ? Effect.void : executeCommands(lock, []);
        yield* staged ? executeCommands(pending, []) : Effect.void;
        const failures = [...freed.failures, ...held.failures];
        yield* failures.length === 0 ? Effect.void : Effect.fail(failures);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeTypescript };
