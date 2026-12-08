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

const manifest = (registry: string, version: SemVer.SemVer) =>
    Effect.tryPromise({ try: () => packageRegistryView(registry, SemVer.format(version), ['deprecated', 'dependencies', 'version', '--json']), catch: unanswered(`${registry}@${SemVer.format(version)}`) }).pipe(Effect.map(parseRegistryViewJson), Effect.flatMap(Schema.decodeUnknownEffect(Release)));

const exact = (name: string, spec: string) =>
    Option.gen(function* () {
        const parsed = yield* Option.liftThrowable(npa.resolve)(name, spec);
        const target = parsed.type === 'alias' ? parsed.subSpec : parsed;
        const registry = yield* Option.fromNullishOr(target.name);
        const version = yield* Result.getSuccess(SemVer.parse(yield* Option.fromNullishOr(target.fetchSpec)));
        return { registry, version, spelled: parsed === target ? '' : `npm:${registry}@` };
    });

const complete = (dependencies: Record.ReadonlyRecord<string, string>, seen: ReadonlySet<string>): Effect.Effect<boolean, Cause.UnknownError | Schema.SchemaError> =>
    Effect.forEach(
        Record.toEntries(dependencies).flatMap(([name, spec]) =>
            exact(name, spec).pipe(
                Option.filter(({ registry }) => !seen.has(registry)),
                Option.toArray,
            ),
        ),
        Effect.fnUntraced(function* ({ registry, version }) {
            const { time } = yield* releases(registry);
            return Record.has(time, SemVer.format(version)) && (yield* complete((yield* manifest(registry, version)).dependencies ?? {}, new Set([...seen, registry])));
        }),
        { concurrency: 'unbounded' },
    ).pipe(Effect.map(Boolean.every));

const ranked = Order.mapInput(Order.Tuple([SemVer.Order, Boolean.Order, DateTime.Order]), ({ version, published }: { readonly version: SemVer.SemVer; readonly published: DateTime.Utc }) => [SemVer.release(version), !SemVer.isPrerelease(version), published] as const);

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
            Record.map(supported, (support) =>
                Effect.try({
                    try: () => {
                        const { resolve } = createRequire(createRequire(join(root, 'package.json')).resolve(`${support.package}/package.json`));
                        const { optionalDependencies = {} } = readJsonFile<{ readonly optionalDependencies?: Record.ReadonlyRecord<string, unknown> }>(resolve('./package.json'));
                        return readJsonFile<object>(Array.getUnsafe(Array.filterMap([`./${support.file}`, ...Record.keys(optionalDependencies).map((name) => `${name}/${support.file}`)], Filter.try(resolve)), 0));
                    },
                    catch: (cause) => new Cause.UnknownError(cause, `${support.package} and its installed optional dependencies hold no ${support.file}`),
                }).pipe(
                    Effect.map((document) => support.path.reduce<unknown>((node, key) => (Predicate.hasProperty(node, key) ? node[key] : undefined), document)),
                    Effect.filterOrFail(Predicate.isObject, (listing) => new Cause.UnknownError(listing, `${support.file} of ${support.package} holds no object at ${support.path.join('.')}`)),
                    Effect.map((listing) => Record.keys(listing).map((version) => [support.package, version] as const)),
                ),
            ),
        );
        const files = yield* Effect.filter(Array.dedupe([...(getCatalogManager(root)?.getCatalogDefinitionFilePaths() ?? []), ...Record.values(projectsConfigurations.projects).map((project) => join(project.root, 'package.json'))]), (file) => fs.exists(join(root, file)), { concurrency: 'unbounded' });
        const opened = yield* Effect.forEach(files, (file) => Effect.map(fs.readFileString(join(root, file)), (text) => ({ file, tokens: [...new Parser().parse(text)] })), { concurrency: 'unbounded' });
        const rows = opened.flatMap(({ file, tokens }) => tokens.flatMap(select).map((row) => ({ file, tokens, ...row })));
        const pinned = rows.flatMap((row) =>
            Option.fromNullishOr(CST.resolveAsScalar(row.token)).pipe(
                Option.flatMap(({ value }) => exact(row.name, value)),
                Option.map((pin) => ({ ...row, ...pin })),
                Option.toArray,
            ),
        );
        const advance = Effect.fnUntraced(function* (pins: typeof pinned, bounds: Effect.Success<typeof installed>) {
            const [moved, failures] = yield* Effect.partition(
                Record.values(Array.groupBy(pins, ({ name, spelled, version }) => `${name}@${spelled}${SemVer.format(version)}`)),
                Effect.fnUntraced(function* (group) {
                    const { name, registry, version } = Array.headNonEmpty(group);
                    const { distTags, time } = yield* releases(registry);
                    const published = time[SemVer.format(version)] ?? DateTime.makeUnsafe(0);
                    const newer = (bounds[name] ?? Record.toEntries(distTags))
                        .flatMap(([tag, text]) => Option.toArray(Option.all({ tag: Option.some(tag), version: Result.getSuccess(SemVer.parse(text)), published: Record.get(time, text) })))
                        .filter((head) => ranked(head, { version, published }) > 0 && DateTime.isGreaterThanOrEqualTo(head.published, published))
                        .toSorted(Order.flip(ranked));
                    const head = yield* Effect.findFirst(
                        newer,
                        Effect.fnUntraced(function* (candidate) {
                            const { deprecated, dependencies = {} } = yield* manifest(registry, candidate.version);
                            return deprecated === undefined && (yield* complete(dependencies, new Set([registry])));
                        }),
                    );
                    return Array.cartesian(group, Option.toArray(head));
                }),
                { concurrency: 16 },
            );
            const moves = moved.flat();
            yield* Effect.forEach(moves, ([pin, head]) => Console.log(`${pin.name} ${SemVer.format(pin.version)} -> ${SemVer.format(head.version)} (${head.tag}, published ${DateTime.formatIso(head.published)}) in ${pin.file}`), { discard: true });
            yield* Effect.forEach(moves, ([pin, head]) => Effect.sync(() => CST.setScalarValue(pin.token, `${pin.spelled}${SemVer.format(head.version)}`)), { discard: true });
            const written = dryRun ? [] : moves.map(([pin]) => pin);
            yield* Effect.forEach(new Map(written.map(({ file, tokens }) => [file, tokens])), ([file, tokens]) => fs.writeFileString(join(root, file), tokens.map((token) => CST.stringify(token)).join('')), { discard: true });
            return { written, failures };
        });
        const executeCommands = (commands: readonly Array.NonEmptyReadonlyArray<string>[], flags: readonly string[]) => Effect.forEach(commands, (argv) => run(Array.appendAll(argv, flags), { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        const [limited, free] = Array.partition(pinned, (row) => (Record.has(supported, row.name) ? Result.succeed(row) : Result.fail(row)));
        const freed = yield* advance(free, {});
        const staged = Array.isReadonlyArrayNonEmpty(limited) && freed.written.some(({ name }) => Record.values(supported).some((support) => support.package === name));
        yield* Effect.when(executeCommands(lock, unscripted), Effect.succeed(staged));
        const held = yield* advance(limited, yield* installed);
        yield* Effect.when(executeCommands(lock, []), Effect.succeed(freed.written.length + held.written.length > 0));
        yield* Effect.when(executeCommands(pending, []), Effect.succeed(staged));
        const failures = [...freed.failures, ...held.failures];
        yield* Effect.when(Effect.fail(failures), Effect.succeed(failures.length > 0));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeTypescript };
