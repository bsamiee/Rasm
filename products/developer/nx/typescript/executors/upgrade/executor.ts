import { createRequire } from 'node:module';
import { join, posix, resolve } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import { getCatalogManager, getLockFileName } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Cause, Console, DateTime, Effect, FileSystem, Filter, Match, Option, Order, pipe, Predicate, Record, Result, Schema, SemVer, String, Struct, UndefinedOr } from 'effect';
import npa from 'npm-package-arg';
import { fetchRegistryMetadata } from 'nx/src/utils/min-release-age/packument';
import { packageRegistryView, parseRegistryViewJson } from 'nx/src/utils/package-manager';
import { CST, Parser } from 'yaml';

// --- [CONSTANTS] -----------------------------------------------------------------------

const KINDS: Record.ReadonlyRecord<string, 'catalog' | 'dependency' | 'override' | 'patch' | 'include'> = {
    catalog: 'catalog',
    dependencies: 'dependency',
    devDependencies: 'dependency',
    optionalDependencies: 'dependency',
    overrides: 'override',
    patchedDependencies: 'patch',
    include: 'include',
};

// --- [MODELS] --------------------------------------------------------------------------

const decodeReleases = Schema.decodeUnknownEffect(Schema.Struct({ distTags: Schema.Record(Schema.String, Schema.String), time: Schema.Record(Schema.String, Schema.DateTimeUtcFromString) }));
const decodeRelease = Schema.decodeUnknownEffect(Schema.Struct({ deprecated: Schema.optionalKey(Schema.String), dependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.optionalKey) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (map: CST.Token | undefined) => {
    const items: readonly CST.CollectionItem[] = CST.isCollection(map) ? map.items : [];
    return items.flatMap(({ key, value }) => (key === undefined || key === null || value === undefined ? [] : Array.fromNullishOr(CST.resolveAsScalar(key)).map(({ value: name }) => ({ name, key, token: value }))));
};

const select = (token: CST.Token | undefined): readonly (ReturnType<typeof read>[number] & { readonly kind: (typeof KINDS)[string] })[] =>
    token?.type === 'document'
        ? select(token.value)
        : read(token).flatMap((section) =>
              Match.value(section.name).pipe(
                  Match.when('catalogs', () => read(section.token).flatMap((catalog) => read(catalog.token).map((row) => ({ ...row, kind: 'catalog' as const })))),
                  Match.when('workspaces', () => select(section.token)),
                  Match.orElse((name) => Option.match(Record.get(KINDS, name), { onNone: () => [], onSome: (kind) => read(section.token).map((row) => ({ ...row, kind })) })),
              ),
          );

const scalar = (token: CST.Token) => Option.fromNullishOr(CST.resolveAsScalar(token)).pipe(Option.map(({ value }) => value));

const unanswered = (subject: string) => (cause: unknown) => new Cause.UnknownError(cause, `${subject}: no releases read from its registry`);

const releases = (registry: string) => Effect.tryPromise({ try: () => fetchRegistryMetadata(registry), catch: unanswered(registry) }).pipe(Effect.flatMap(decodeReleases));

const manifest = (registry: string, version: SemVer.SemVer) =>
    Effect.tryPromise({ try: () => packageRegistryView(registry, SemVer.format(version), ['deprecated', 'dependencies', 'version', '--json']), catch: unanswered(`${registry}@${SemVer.format(version)}`) }).pipe(Effect.map(parseRegistryViewJson), Effect.flatMap(decodeRelease));

const parse = (name: string, spec: string) =>
    Option.gen(function* () {
        const parsed = yield* Option.liftThrowable(npa.resolve)(name, spec);
        const target = parsed.type === 'alias' ? parsed.subSpec : parsed;
        const registry = yield* Option.fromNullishOr(target.name);
        return { registry, type: target.type, range: yield* Option.fromNullishOr(target.fetchSpec), spelled: parsed === target ? '' : `npm:${registry}@` };
    });

const exact = (name: string, spec: string) => parse(name, spec).pipe(Option.flatMap(({ registry, range, spelled }) => Result.getSuccess(SemVer.parse(range)).pipe(Option.map((version) => ({ registry, version, spelled })))));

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

const upgrade = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        lock: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Commands run in order from the workspace root once a pin moves' }),
        supported: Schema.Struct({ package: Schema.NonEmptyString, file: Schema.NonEmptyString, path: Schema.Array(Schema.String) })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'JSON file of an installed package, or of its optional dependency, whose object at path keys registry names to objects keyed by the versions each name is limited to' }),
        unscripted: executor.defaulted(Schema.String.pipe(Schema.Array), [], 'Flags each lock command takes to install without lifecycle scripts'),
        pending: executor.defaulted(Schema.String.pipe(Schema.NonEmptyArray, Schema.Array), [], 'Commands run in order from the workspace root after the lock commands to build what an install without lifecycle scripts skipped'),
    }).annotate({
        description:
            'Moves exact versions in catalogs and package manifests, npm: aliases included, to the highest undeprecated dist-tag head or supported version published since with every exactly pinned dependency published, stable before prerelease, carrying each move into caret floors of other catalogs, versioned override parents, patched dependency keys and their patch files, and exact pins of tracked npm lockfile projects outside the workspace, installs without scripts once the package holding supported versions moves, moves supported-limited names against the installed package, then runs the lock commands, refreshes the outside npm lockfiles, and runs the commands building what the unscripted install skipped',
    }),
    function* ({ dryRun, lock, supported, unscripted, pending }, { root, projectsConfigurations }) {
        const fs = yield* FileSystem.FileSystem;
        const listing = UndefinedOr.match(supported, {
            onUndefined: () => Effect.succeed(Record.empty<string, readonly (readonly [string, string])[]>()),
            onDefined: (support) =>
                fs.realPath(join(root, 'node_modules', support.package)).pipe(
                    Effect.flatMap((folder) =>
                        Effect.try({
                            try: () => {
                                const { resolve: located } = createRequire(join(folder, 'package.json'));
                                const { optionalDependencies = {} } = readJsonFile<{ readonly optionalDependencies?: Record.ReadonlyRecord<string, unknown> }>(join(folder, 'package.json'));
                                return readJsonFile<object>(Array.getUnsafe(Array.filterMap([`./${support.file}`, ...Record.keys(optionalDependencies).map((name) => `${name}/${support.file}`)], Filter.try(located)), 0));
                            },
                            catch: (cause) => new Cause.UnknownError(cause, `${support.package} and its installed optional dependencies hold no ${support.file}`),
                        }),
                    ),
                    Effect.map((document) => support.path.reduce<unknown>((node, key) => (Predicate.hasProperty(node, key) ? node[key] : undefined), document)),
                    Effect.filterOrFail(Predicate.isObject, (components) => new Cause.UnknownError(components, `${support.file} of ${support.package} holds no object at ${support.path.join('.')}`)),
                    Effect.map((components: Record.ReadonlyRecord<string, unknown>) => Record.map(components, (versions) => (Predicate.isObject(versions) ? Record.keys(versions).map((version) => [support.package, version] as const) : []))),
                ),
        });
        const open = (file: string, outside: boolean) => Effect.map(fs.readFileString(join(root, file)), (text) => ({ file, outside, tokens: [...new Parser().parse(text)] }));
        const present = (candidates: readonly string[]) => Effect.filter(Array.dedupe(candidates), (file) => fs.exists(join(root, file)), { concurrency: 'unbounded' });
        const files = yield* present([...(getCatalogManager(root)?.getCatalogDefinitionFilePaths() ?? []), ...Record.values(projectsConfigurations.projects).map((project) => posix.join(project.root, 'package.json'))]);
        const primary = yield* Effect.forEach(files, (file) => open(file, false), { concurrency: 'unbounded' });
        const included = yield* present(primary.flatMap(({ file, tokens }) => tokens.flatMap(select).flatMap(({ name, kind }) => (kind === 'include' && /^\.\.?\//u.test(name) ? [posix.join(posix.dirname(file), name)] : []))).filter((file) => !files.includes(file)));
        const tracked = yield* run(['git', 'ls-files', '-z', '--', `:(glob)**/${getLockFileName('npm')}`], { cwd: root });
        const foreign = yield* present(
            tracked.stdout
                .split('\0')
                .filter(String.isNonEmpty)
                .map((lockfile) => posix.join(posix.dirname(lockfile), 'package.json'))
                .filter((file) => !files.includes(file)),
        );
        const opened = [...primary, ...(yield* Effect.forEach(included, (file) => open(file, false), { concurrency: 'unbounded' })), ...(yield* Effect.forEach(foreign, (file) => open(file, true), { concurrency: 'unbounded' }))];
        const rows = opened.flatMap(({ file, outside, tokens }) => tokens.flatMap(select).map((row) => ({ file, outside, tokens, ...row })));
        const pinned = rows.flatMap((row) =>
            (row.kind === 'catalog' || row.kind === 'dependency') && !row.outside
                ? scalar(row.token).pipe(
                      Option.flatMap((value) => exact(row.name, value)),
                      Option.map((pin) => ({ ...row, ...pin })),
                      Option.toArray,
                  )
                : [],
        );
        const advance = Effect.fnUntraced(function* (pins: typeof pinned, bounds: Option.Option<Record.ReadonlyRecord<string, readonly (readonly [string, string])[]>>) {
            const [moved, failures] = yield* Effect.partition(
                Record.values(Array.groupBy(pins, ({ name, spelled, version }) => `${name}@${spelled}${SemVer.format(version)}`)),
                Effect.fnUntraced(function* (group) {
                    const { registry, version } = Array.headNonEmpty(group);
                    const { distTags, time } = yield* releases(registry);
                    const published = time[SemVer.format(version)] ?? DateTime.makeUnsafe(0);
                    const candidates: readonly (readonly [string, string])[] = Option.match(bounds, { onNone: () => Record.toEntries(distTags), onSome: (held) => held[registry] ?? [] });
                    const newer = candidates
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
            const edits = [
                ...new Map(
                    [
                        ...moves.map(([pin, head]) => ({ ...pin, value: `${pin.spelled}${SemVer.format(head.version)}`, context: {}, renamed: undefined })),
                        ...moves.flatMap(([pin, { version }]) => {
                            const current = SemVer.format(pin.version);
                            const next = SemVer.format(version);
                            const before = `${pin.registry}@${current}`;
                            const after = `${pin.registry}@${next}`;
                            return rows.flatMap((row) =>
                                Match.value(row.kind).pipe(
                                    Match.withReturnType<readonly ((typeof rows)[number] & { readonly value: string; readonly context: Parameters<typeof CST.setScalarValue>[2]; readonly renamed?: { readonly from: string; readonly to: string } })[]>(),
                                    Match.when('catalog', () =>
                                        pin.kind === 'catalog' && row.name === pin.name && row.token !== pin.token
                                            ? scalar(row.token).pipe(
                                                  Option.flatMap((value) => parse(row.name, value)),
                                                  Option.filter(({ registry, type, range }) => registry === pin.registry && type === 'range' && range.startsWith('^')),
                                                  Option.map(({ spelled }) => ({ ...row, value: `${spelled}^${SemVer.isPrerelease(version) ? `${pipe(version, SemVer.release, SemVer.format)}-0` : next}`, context: {} })),
                                                  Option.toArray,
                                              )
                                            : [],
                                    ),
                                    Match.when('dependency', () =>
                                        pin.kind === 'catalog' && row.outside && row.name === pin.name
                                            ? scalar(row.token).pipe(
                                                  Option.flatMap((value) => exact(row.name, value)),
                                                  Option.filter(({ registry, version: held }) => registry === pin.registry && Order.isLessThan(SemVer.Order)(held, version)),
                                                  Option.map(({ spelled }) => ({ ...row, value: `${spelled}${next}`, context: {} })),
                                                  Option.toArray,
                                              )
                                            : [],
                                    ),
                                    Match.when('override', () => {
                                        const segments = row.name.split('>');
                                        const parents = segments.slice(0, -1);
                                        return parents.includes(before) ? [{ ...row, token: row.key, value: [...parents.map((segment) => (segment === before ? after : segment)), ...segments.slice(-1)].join('>'), context: { implicitKey: true } }] : [];
                                    }),
                                    Match.when('patch', () =>
                                        row.name === before
                                            ? [
                                                  { ...row, token: row.key, value: after, context: { implicitKey: true } },
                                                  ...scalar(row.token).pipe(
                                                      Option.map((held) => ({ held, at: held.lastIndexOf(`@${current}`) })),
                                                      Option.filter(({ at }) => at >= 0),
                                                      Option.map(({ held, at }) => ({ held, value: `${held.slice(0, at)}@${next}${held.slice(at + current.length + 1)}` })),
                                                      Option.map(({ held, value }) => ({ ...row, value, context: {}, renamed: { from: resolve(root, posix.dirname(row.file), held), to: resolve(root, posix.dirname(row.file), value) } })),
                                                      Option.toArray,
                                                  ),
                                              ]
                                            : [],
                                    ),
                                    Match.orElse(() => []),
                                ),
                            );
                        }),
                    ].map((edit) => [edit.token, edit] as const),
                ).values(),
            ];
            yield* Effect.forEach(moves, ([pin, head]) => Console.log(`${pin.name} ${SemVer.format(pin.version)} -> ${SemVer.format(head.version)} (${head.tag}, published ${DateTime.formatIso(head.published)}) in ${pin.file}`), { discard: true });
            yield* Effect.forEach(
                edits.flatMap((edit) =>
                    scalar(edit.token).pipe(
                        Option.filter((held) => held !== edit.value && !moves.some(([pin]) => pin.token === edit.token)),
                        Option.map((held) => `${held} -> ${edit.value} in ${edit.file}`),
                        Option.toArray,
                    ),
                ),
                Console.log,
                { discard: true },
            );
            yield* Effect.forEach(edits, (edit) => Effect.sync(() => CST.setScalarValue(edit.token, edit.value, edit.context)), { discard: true });
            const written = dryRun ? [] : edits;
            yield* Effect.forEach(new Map(written.map(({ file, tokens }) => [file, tokens])), ([file, tokens]) => fs.writeFileString(join(root, file), tokens.map((token) => CST.stringify(token)).join('')), { discard: true });
            yield* Effect.forEach(
                written.flatMap(({ renamed }) => (renamed !== undefined && renamed.from !== renamed.to ? [renamed] : [])),
                ({ from, to }) => fs.rename(from, to),
                { discard: true },
            );
            return { moved: dryRun ? [] : moves.map(([pin]) => pin), outside: Array.dedupe(written.filter(Struct.get('outside')).map(({ file }) => posix.dirname(file))), failures };
        });
        const executeCommands = (commands: readonly Array.NonEmptyReadonlyArray<string>[], flags: readonly string[]) => Effect.forEach(commands, (argv) => run(Array.appendAll(argv, flags), { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        const components = yield* listing;
        const [limited, free] = Array.partition(pinned, (row) => (Record.has(components, row.registry) ? Result.succeed(row) : Result.fail(row)));
        const freed = yield* advance(free, Option.none());
        const staged = Array.isReadonlyArrayNonEmpty(limited) && freed.moved.some(({ registry }) => registry === supported?.package);
        yield* staged ? executeCommands(lock, unscripted) : Effect.void;
        const held = yield* advance(limited, Option.some(yield* listing));
        yield* Array.isReadonlyArrayNonEmpty(freed.moved) || Array.isReadonlyArrayNonEmpty(held.moved) ? executeCommands(lock, []) : Effect.void;
        yield* Effect.forEach(Array.dedupe([...freed.outside, ...held.outside]), (folder) => run(['npm', 'install', '--package-lock-only', '--prefix', folder], { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* staged ? executeCommands(pending, []) : Effect.void;
        const failures = [...freed.failures, ...held.failures];
        yield* Array.isReadonlyArrayNonEmpty(failures) ? Effect.fail(failures) : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
