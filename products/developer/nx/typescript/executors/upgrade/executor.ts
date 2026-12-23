import { createRequire } from 'node:module';
import { join, posix, resolve } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import { getCatalogManager, getLockFileName } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Cache, Cause, Console, DateTime, Effect, FileSystem, Filter, HashSet, Match, Option, Order, pipe, Predicate, Record, Result, Schema, SemVer, String, Struct, UndefinedOr } from 'effect';
import npa from 'npm-package-arg';
import { fetchRegistryMetadata } from 'nx/src/utils/min-release-age/packument';
import { packageRegistryView, parseRegistryViewJson } from 'nx/src/utils/package-manager';
import { CST, Parser } from 'yaml';

// --- [VALUES] --------------------------------------------------------------------------

const KINDS: Record.ReadonlyRecord<string, 'catalog' | 'dependency' | 'override' | 'patch' | 'include'> = { catalog: 'catalog', dependencies: 'dependency', devDependencies: 'dependency', optionalDependencies: 'dependency', overrides: 'override', patchedDependencies: 'patch', include: 'include' };

// --- [TYPES] ---------------------------------------------------------------------------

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

const parse = (name: string, spec: string) =>
    Option.gen(function* () {
        const parsed = yield* Option.liftThrowable(npa.resolve)(name, spec);
        const target = parsed.type === 'alias' ? parsed.subSpec : parsed;
        const registry = yield* Option.fromNullishOr(target.name);
        return { registry, type: target.type, range: yield* Option.fromNullishOr(target.fetchSpec), spelled: parsed === target ? '' : `npm:${registry}@` };
    });

const exact = (name: string, spec: string) => parse(name, spec).pipe(Option.flatMap(({ registry, range, spelled }) => Result.getSuccess(SemVer.parse(range)).pipe(Option.map((version) => ({ registry, version, spelled })))));

const ranked = Order.mapInput(Order.Tuple([SemVer.Order, Boolean.Order, DateTime.Order]), ({ version, published }: { readonly version: SemVer.SemVer; readonly published: DateTime.Utc }) => [SemVer.release(version), !SemVer.isPrerelease(version), published] as const);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        lock: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Commands run in order from the workspace root once a pin moves' }),
        supported: Schema.Struct({ package: Schema.NonEmptyString, file: Schema.NonEmptyString, path: Schema.Array(Schema.String) })
            .pipe(Schema.optionalKey)
            .annotate({ description: 'JSON file of an installed package, or of its optional dependency, whose object at path keys registry names to objects keyed by the versions each name is limited to' }),
        unscripted: executor.defaulted(Schema.String.pipe(Schema.Array), [], 'Flags each lock command takes to install without lifecycle scripts'),
        pending: executor.defaulted(Schema.String.pipe(Schema.NonEmptyArray, Schema.Array), [], 'Commands run in order from the workspace root after the lock commands to build what an install without lifecycle scripts skipped'),
        aligned: executor.defaulted(Schema.Record(Schema.String, Schema.String.pipe(Schema.Array)), {}, 'Named groups of package names or globs whose pins move together, each member taking the versions a supported member is limited to'),
        prune: executor.defaulted(Schema.String.pipe(Schema.NonEmptyArray, Schema.Array), [], 'Commands run in order from the workspace root once every other command succeeds after a pin moves, removing what the moved versions left stale'),
    }).annotate({
        description:
            'Moves exact versions in catalogs and package manifests, npm: aliases included, to the highest undeprecated dist-tag head or supported version published since with every exactly pinned dependency published, stable before prerelease, carrying each move into caret floors of other catalogs, versioned override parents, patched dependency keys and their patch files, those of packages a moved one pins included, and exact pins of tracked npm lockfile projects outside the workspace, installs without scripts once the package holding supported versions moves, moves supported-limited names and the aligned groups holding them against the installed package, then runs the lock commands, refreshes the outside npm lockfiles, runs the commands building what the unscripted install skipped, and removes what the moved versions left stale',
    }),
    function* ({ dryRun, lock, supported, unscripted, pending, aligned, prune }, { root, projectsConfigurations }) {
        const fs = yield* FileSystem.FileSystem;
        const releases = yield* Cache.makeWith((name: string) => Effect.tryPromise({ try: () => fetchRegistryMetadata(name), catch: unanswered(name) }).pipe(Effect.flatMap(decodeReleases)), { capacity: Infinity });
        const manifests = yield* Cache.makeWith(
            ([name, version]: readonly [string, string]) => {
                const invalid = unanswered(`${name}@${version}`);
                return Effect.tryPromise({ try: () => packageRegistryView(name, version, ['deprecated', 'dependencies', 'version', '--json']), catch: invalid }).pipe(
                    Effect.flatMap((raw) => Effect.try({ try: (): unknown => parseRegistryViewJson(raw), catch: invalid })),
                    Effect.flatMap(decodeRelease),
                );
            },
            { capacity: Infinity },
        );
        const complete = (dependencies: Record.ReadonlyRecord<string, string>, seen: HashSet.HashSet<readonly [string, string]>): Effect.Effect<boolean, Cause.UnknownError | Schema.SchemaError> =>
            Effect.forEach(
                Record.toEntries(dependencies).flatMap(([name, spec]) =>
                    exact(name, spec).pipe(
                        Option.map(({ registry, version }) => [registry, SemVer.format(version)] as const),
                        Option.filter((version) => !HashSet.has(seen, version)),
                        Option.toArray,
                    ),
                ),
                Effect.fnUntraced(function* (release) {
                    const [registry, version] = release;
                    const { time } = yield* Cache.get(releases, registry);
                    return Record.has(time, version) && (yield* complete((yield* Cache.get(manifests, release)).dependencies ?? {}, HashSet.add(seen, release)));
                }),
                { concurrency: 'unbounded' },
            ).pipe(Effect.map(Boolean.every));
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
        const open = (file: string, outside: boolean) =>
            Effect.map(fs.readFileString(join(root, file)), (text) => {
                const tokens = [...new Parser().parse(text)];
                return tokens.flatMap(select).map((row) => ({ ...row, file, outside, tokens }));
            });
        const present = (candidates: readonly string[]) => Effect.filter(Array.dedupe(candidates), (file) => fs.exists(join(root, file)), { concurrency: 'unbounded' });
        const files = yield* present([...(getCatalogManager(root)?.getCatalogDefinitionFilePaths() ?? []), ...Record.values(projectsConfigurations.projects).map((project) => posix.join(project.root, 'package.json'))]);
        const primary = (yield* Effect.forEach(files, (file) => open(file, false), { concurrency: 'unbounded' })).flat();
        const included = yield* present(
            Array.difference(
                primary.flatMap(({ file, name, kind }) => (kind === 'include' && /^\.\.?\//v.test(name) ? [posix.join(posix.dirname(file), name)] : [])),
                files,
            ),
        );
        const tracked = yield* fs.exists(join(root, '.git')).pipe(
            Effect.flatMap((hasGit) =>
                hasGit
                    ? run(['git', 'ls-files', '-z', '--', `:(glob)**/${getLockFileName('npm')}`], { cwd: root }).pipe(
                          Effect.map(Struct.get('stdout')),
                          Effect.catchTag('ExitError', () => Effect.succeed('')),
                      )
                    : Effect.succeed(''),
            ),
        );
        const foreign = yield* present(
            tracked
                .split('\0')
                .filter(String.isNonEmpty)
                .map((lockfile) => posix.join(posix.dirname(lockfile), 'package.json'))
                .filter((file) => !files.includes(file)),
        );
        const [imported, outside] = yield* Effect.all([Effect.forEach(included, (file) => open(file, false), { concurrency: 'unbounded' }), Effect.forEach(Array.difference(foreign, included), (file) => open(file, true), { concurrency: 'unbounded' })], { concurrency: 'unbounded' });
        const rows = [...primary, ...imported.flat(), ...outside.flat()];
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
                Record.values(Array.groupBy(pins, ({ registry, version }) => `${registry}@${SemVer.format(version)}`)),
                Effect.fnUntraced(function* (group) {
                    const { registry, version } = Array.headNonEmpty(group);
                    const { distTags, time } = yield* Cache.get(releases, registry);
                    const published = time[SemVer.format(version)] ?? DateTime.makeUnsafe(0);
                    const candidates: readonly (readonly [string, string])[] = Option.match(bounds, { onNone: () => Record.toEntries(distTags), onSome: (held) => held[registry] ?? [] });
                    const newer = candidates
                        .flatMap(([tag, text]) => Option.toArray(Option.all({ tag: Option.some(tag), version: Result.getSuccess(SemVer.parse(text)), published: Record.get(time, text) })))
                        .filter((head) => ranked(head, { version, published }) > 0 && DateTime.isGreaterThanOrEqualTo(head.published, published))
                        .toSorted(Order.flip(ranked));
                    const head = yield* Effect.findFirst(
                        newer,
                        Effect.fnUntraced(function* (candidate) {
                            const release = [registry, SemVer.format(candidate.version)] as const;
                            const { deprecated, dependencies = {} } = yield* Cache.get(manifests, release);
                            return deprecated === undefined && (yield* complete(dependencies, HashSet.make(release)));
                        }),
                    );
                    return Array.cartesian(group, Option.toArray(head));
                }),
                { concurrency: 16 },
            );
            const moves = moved.flat();
            const direct = new Map(moves.map(([pin, head]) => [pin.token, `${pin.spelled}${SemVer.format(head.version)}`] as const));
            const manifested = yield* Effect.forEach(moves, ([{ registry }, { version }]) => Cache.get(manifests, [registry, SemVer.format(version)] as const), { concurrency: 'unbounded' });
            const required = manifested.flatMap(({ dependencies = {} }) => Record.toEntries(dependencies).flatMap(([name, spec]) => Option.toArray(exact(name, spec))));
            const patched = rows.flatMap(({ kind, name }) => (kind === 'patch' ? required.filter(({ registry }) => registry === name.slice(0, name.lastIndexOf('@'))).map((next) => [name, next] as const) : []));
            const selectors = new Map(
                [...patched, ...moves.map(([{ registry, version: before }, { version }]) => [`${registry}@${SemVer.format(before)}`, { registry, version }] as const)].map(([before, { registry, version }]) => {
                    const formatted = SemVer.format(version);
                    return [before, { version: formatted, selector: `${registry}@${formatted}` }] as const;
                }),
            );
            const catalogs = Map.groupBy(
                moves.filter(([pin]) => pin.kind === 'catalog'),
                ([pin]) => pin.name,
            );
            const changed = rows.flatMap((row) => {
                const token = row.kind === 'patch' || row.kind === 'override' ? row.key : row.token;
                return scalar(token)
                    .pipe(
                        Option.map((previous) => {
                            const current = { ...row, token, previous };
                            return UndefinedOr.match(direct.get(token), {
                                onDefined: (value) => [{ ...current, value }],
                                onUndefined: () =>
                                    Match.value(row.kind).pipe(
                                        Match.whenOr('catalog', 'dependency', (kind) =>
                                            Option.gen(function* () {
                                                const { registry, range, type, spelled } = yield* parse(row.name, previous);
                                                const eligible = kind === 'catalog' ? type === 'range' && range.startsWith('^') : row.outside;
                                                const before = yield* Result.getSuccess(SemVer.parse(kind === 'catalog' ? range.slice(1) : range));
                                                const [, { version }] = yield* Option.fromUndefinedOr(eligible ? catalogs.get(row.name)?.findLast(([entry, head]) => entry.registry === registry && Order.isLessThan(SemVer.Order)(before, head.version)) : undefined);
                                                const next = kind === 'catalog' && SemVer.isPrerelease(version) ? `${pipe(version, SemVer.release, SemVer.format)}-0` : SemVer.format(version);
                                                return { ...current, value: `${spelled}${kind === 'catalog' ? '^' : ''}${next}` };
                                            }).pipe(Option.toArray),
                                        ),
                                        Match.when('override', () => [
                                            {
                                                ...current,
                                                value: previous
                                                    .split('>')
                                                    .map((part, index, parts) => (index === parts.length - 1 ? part : (selectors.get(part)?.selector ?? part)))
                                                    .join('>'),
                                            },
                                        ]),
                                        Match.when('patch', () =>
                                            Option.fromUndefinedOr(selectors.get(previous)).pipe(
                                                Option.map((revised) => {
                                                    const version = previous.slice(previous.lastIndexOf('@'));
                                                    return [
                                                        { ...current, value: revised.selector },
                                                        ...scalar(row.token).pipe(
                                                            Option.map((path) => ({ path, at: path.lastIndexOf(version) })),
                                                            Option.filter(({ at }) => at >= 0),
                                                            Option.map(({ path, at }) => ({ ...current, token: row.token, previous: path, value: `${path.slice(0, at)}@${revised.version}${path.slice(at + version.length)}` })),
                                                            Option.toArray,
                                                        ),
                                                    ];
                                                }),
                                                Option.getOrElse(Array.empty),
                                            ),
                                        ),
                                        Match.orElse(() => []),
                                    ),
                            });
                        }),
                        Option.getOrElse(Array.empty),
                    )
                    .filter((edit) => edit.previous !== edit.value);
            });
            yield* Effect.forEach(moves, ([pin, head]) => Console.log(`${pin.name} ${SemVer.format(pin.version)} -> ${SemVer.format(head.version)} (${head.tag}, published ${DateTime.formatIso(head.published)}) in ${pin.file}`), { discard: true });
            yield* Effect.forEach(
                changed.filter((edit) => !direct.has(edit.token)),
                ({ file, previous, value }) => Console.log(`${previous} -> ${value} in ${file}`),
                { discard: true },
            );
            const written = dryRun ? [] : changed;
            yield* Effect.forEach(written, ({ token, key, value }) => Effect.sync(() => CST.setScalarValue(token, value, { implicitKey: token === key })), { discard: true });
            yield* Effect.forEach(new Map(written.map(({ file, tokens }) => [file, tokens])), ([file, tokens]) => fs.writeFileString(join(root, file), tokens.map((token) => CST.stringify(token)).join('')), { discard: true });
            yield* Effect.forEach(
                written.filter(({ kind, token, key }) => kind === 'patch' && token !== key),
                ({ file, previous, value }) => {
                    const directory = posix.dirname(file);
                    const from = resolve(root, directory, previous);
                    const to = resolve(root, directory, value);
                    return from === to ? Effect.void : fs.rename(from, to);
                },
                { discard: true },
            );
            return { moved: dryRun ? [] : moves.map(([pin]) => pin), outside: Array.dedupe(written.filter(Struct.get('outside')).map(({ file }) => posix.dirname(file))), failures };
        });
        const executeCommands = (commands: readonly Array.NonEmptyReadonlyArray<string>[], flags: readonly string[]) => Effect.forEach(commands, (argv) => run(Array.appendAll(argv, flags), { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        const align = (limits: Record.ReadonlyRecord<string, readonly (readonly [string, string])[]>) =>
            Record.union(
                Record.fromEntries(
                    pinned.flatMap(({ registry }) =>
                        Record.values(aligned)
                            .filter((globs) => globs.some((glob) => posix.matchesGlob(registry, glob)))
                            .flatMap((globs) => Record.toEntries(limits).filter(([name]) => globs.some((glob) => posix.matchesGlob(name, glob))))
                            .map(([, versions]) => [registry, versions] as const),
                    ),
                ),
                limits,
                (_, own) => own,
            );
        const components = align(yield* listing);
        const [limited, free] = Array.partition(pinned, (row) => (Record.has(components, row.registry) ? Result.succeed(row) : Result.fail(row)));
        const freed = yield* advance(free, Option.none());
        const staged = Array.isReadonlyArrayNonEmpty(limited) && freed.moved.some(({ registry }) => registry === supported?.package);
        yield* staged ? executeCommands(lock, unscripted) : Effect.void;
        const held = yield* advance(limited, Option.some(staged ? align(yield* listing) : components));
        const moved = Array.isReadonlyArrayNonEmpty(freed.moved) || Array.isReadonlyArrayNonEmpty(held.moved);
        yield* moved ? executeCommands(lock, []) : Effect.void;
        yield* Effect.forEach(Array.dedupe([...freed.outside, ...held.outside]), (folder) => run(['npm', 'install', '--package-lock-only', '--prefix', folder], { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* staged ? executeCommands(pending, []) : Effect.void;
        yield* moved ? executeCommands(prune, []) : Effect.void;
        const failures = [...freed.failures, ...held.failures];
        yield* Array.isReadonlyArrayNonEmpty(failures) ? Effect.fail(failures) : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
