import { dirname, join, posix, resolve } from 'node:path';
import { detectPackageManager } from '@nx/devkit';
import { getCatalogManager, getLockFileName, globWithWorkspaceContext } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { newestRelease } from '@rasm/nx/release/newest-release';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Boolean, Cache, Cause, Console, DateTime, Effect, FileSystem, HashSet, Match, Option, Order, pipe, Record, Result, Schema, Semaphore, SemVer, Struct, UndefinedOr } from 'effect';
import npa from 'npm-package-arg';
import { installPackageToTmpAsync } from 'nx/src/devkit-internals';
import { fetchRegistryMetadata } from 'nx/src/utils/min-release-age/packument';
import { packageRegistryView, parseRegistryViewJson } from 'nx/src/utils/package-manager';
import { CST, Parser } from 'yaml';
import { SupportedVersions } from '#/supported-versions';

// --- [VALUES] --------------------------------------------------------------------------

const KINDS: Record.ReadonlyRecord<string, 'catalog' | 'dependency' | 'override' | 'patch' | 'include'> = { catalog: 'catalog', dependencies: 'dependency', devDependencies: 'dependency', optionalDependencies: 'dependency', overrides: 'override', patchedDependencies: 'patch', include: 'include' };

// --- [TYPES] ---------------------------------------------------------------------------

const decodeReleases = Schema.decodeUnknownEffect(Schema.Struct({ distTags: Schema.Record(Schema.String, Schema.String), time: Schema.Record(Schema.String, Schema.DateTimeUtcFromString) }));
const decodeRelease = Schema.decodeUnknownEffect(Schema.Struct({ deprecated: Schema.optionalKey(Schema.String), dependencies: Schema.Record(Schema.String, Schema.String).pipe(Schema.optionalKey) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (map: CST.Token | undefined) => {
    const items: readonly CST.CollectionItem[] = CST.isCollection(map) ? map.items : [];
    return items.flatMap(({ key, value }) => (key === undefined || key === null || value === undefined ? [] : Array.fromNullishOr(CST.resolveAsScalar(key)).map((entry) => ({ name: entry.value, key, token: value }))));
};

const pinRows = (token: CST.Token | undefined): readonly (ReturnType<typeof read>[number] & { readonly kind: (typeof KINDS)[string] })[] =>
    token?.type === 'document'
        ? pinRows(token.value)
        : read(token).flatMap((section) => {
              const groups = section.name === 'catalogs' ? read(section.token).map(Struct.get('token')) : [section.token];
              const kind = section.name === 'catalogs' ? 'catalog' : KINDS[section.name];
              const rows = groups.flatMap(read).flatMap((row) => (kind === undefined ? [] : [{ ...row, kind }]));
              return section.name === 'workspaces' ? pinRows(section.token) : rows;
          });

const scalar = (token: CST.Token) => Option.fromNullishOr(CST.resolveAsScalar(token)).pipe(Option.map(({ value }) => value));

const registryError = (subject: string) => (cause: unknown) => new Cause.UnknownError(cause, `${subject}: no releases read from its registry`);

const parse = (name: string, spec: string) =>
    Option.gen(function* () {
        const specifier = yield* Option.liftThrowable(npa.resolve)(name, spec);
        const target = specifier.type === 'alias' ? specifier.subSpec : specifier;
        const registry = yield* Option.fromNullishOr(target.name);
        return { registry, type: target.type, range: yield* Option.fromNullishOr(target.fetchSpec), aliasPrefix: specifier === target ? '' : `npm:${registry}@` };
    });

const exact = (name: string, spec: string) => parse(name, spec).pipe(Option.flatMap(({ registry, range, aliasPrefix }) => Result.getSuccess(SemVer.parse(range)).pipe(Option.map((version) => ({ registry, version, aliasPrefix })))));

const releaseOrder = Order.mapInput(Order.Tuple([SemVer.Order, Boolean.Order, DateTime.Order]), ({ version, published }: { readonly version: SemVer.SemVer; readonly published: DateTime.Utc }) => [SemVer.release(version), !SemVer.isPrerelease(version), published] as const);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const upgradeExecutor = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        lockCommands: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Commands run in order from the workspace root once a pin moves' }),
        supported: SupportedVersions.Source.pipe(Schema.optionalKey).annotate({ description: 'JSON file of an installed package, or of its optional dependency, whose object at path keys registry names to objects keyed by the versions each name is limited to' }),
        aligned: executor.withDefault(Schema.Record(Schema.String, Schema.String.pipe(Schema.Array)), {}, 'Named groups of package names or globs whose pins move together, each member taking the versions a supported member is limited to'),
    }).annotate({
        description:
            'Moves exact versions in catalogs and package manifests, npm: aliases included, to the highest undeprecated dist-tag head or supported version published since with every exactly pinned dependency published, stable before prerelease, carrying each move into caret floors of other catalogs, versioned override parents, patched dependency keys and their patch files, those of packages a moved one pins included, and exact pins of tracked npm lockfile projects outside the workspace, reads supported versions from the release its package moves to in a folder of its own, moves supported-limited names and the aligned groups holding them against those, then runs the lock commands and refreshes the outside npm lockfiles',
    }),
    function* ({ dryRun, lockCommands, supported, aligned }, { root, parallel, projectsConfigurations }) {
        const fs = yield* FileSystem.FileSystem;
        const lookups = Semaphore.makeUnsafe(parallel);
        const releases = yield* Cache.makeWith((name: string) => Effect.tryPromise({ try: () => fetchRegistryMetadata(name), catch: registryError(name) }).pipe(lookups.withPermit, Effect.flatMap(decodeReleases)), { capacity: Infinity });
        const manifests = yield* Cache.makeWith(
            ([name, version]: readonly [string, string]) => {
                const invalid = registryError(`${name}@${version}`);
                return Effect.tryPromise({ try: () => packageRegistryView(name, version, ['deprecated', 'dependencies', 'version', '--json']), catch: invalid }).pipe(
                    lookups.withPermit,
                    Effect.flatMap((raw) => Effect.try({ try: (): unknown => parseRegistryViewJson(raw), catch: invalid })),
                    Effect.flatMap(decodeRelease),
                );
            },
            { capacity: Infinity },
        );
        const dependencyPins = (dependencies: Record.ReadonlyRecord<string, string>) => Record.toEntries(dependencies).flatMap(([name, spec]) => Option.toArray(exact(name, spec)));
        const isPublished = (dependencies: Record.ReadonlyRecord<string, string>, visited: HashSet.HashSet<readonly [string, string]>): Effect.Effect<boolean, Cause.UnknownError | Schema.SchemaError> =>
            Effect.forEach(
                dependencyPins(dependencies)
                    .map(({ registry, version }) => [registry, SemVer.format(version)] as const)
                    .filter((release) => !HashSet.has(visited, release)),
                Effect.fnUntraced(function* (release) {
                    const [registry, version] = release;
                    const { time } = yield* Cache.get(releases, registry);
                    return Record.has(time, version) && (yield* isPublished((yield* Cache.get(manifests, release)).dependencies ?? {}, HashSet.add(visited, release)));
                }),
                { concurrency: 'unbounded' },
            ).pipe(Effect.map(Boolean.every));
        const open = (paths: Iterable<string>, outside: boolean) =>
            Effect.forEach(
                paths,
                Effect.fnUntraced(function* (file) {
                    const tokens = Option.toArray(yield* NxWorkspace.readOptional(join(root, file))).flatMap((text) => [...new Parser().parse(text)]);
                    return tokens.flatMap(pinRows).map((row) => ({ ...row, file, outside, tokens }));
                }),
                { concurrency: 'unbounded' },
            ).pipe(Effect.map(Array.flatten));
        const files = new Set([...(getCatalogManager(root)?.getCatalogDefinitionFilePaths() ?? []), ...Record.values(projectsConfigurations.projects).map((project) => posix.join(project.root, 'package.json'))]);
        const primary = yield* open(files, false);
        const includedFiles = new Set(primary.flatMap(({ file, name, kind }) => (kind === 'include' && /^\.\.?\//v.test(name) ? [posix.join(posix.dirname(file), name)] : []))).difference(files);
        const lockfiles = yield* Effect.promise(() => globWithWorkspaceContext(root, [`**/${getLockFileName('npm')}`]));
        const foreign = new Set(lockfiles.map((lockfile) => posix.join(posix.dirname(lockfile), 'package.json'))).difference(files.union(includedFiles));
        const rows = [...primary, ...(yield* open(includedFiles, false)), ...(yield* open(foreign, true))];
        const exactPins = rows.flatMap((row) =>
            (row.kind === 'catalog' || row.kind === 'dependency') && !row.outside
                ? scalar(row.token).pipe(
                      Option.flatMap((value) => exact(row.name, value)),
                      Option.map((pin) => ({ ...row, ...pin })),
                      Option.toArray,
                  )
                : [],
        );
        const advance = Effect.fnUntraced(function* (pins: typeof exactPins, bounds: Option.Option<Record.ReadonlyRecord<string, readonly string[]>>) {
            const [movesByPin, failures] = yield* Effect.partition(
                Record.values(Array.groupBy(pins, ({ registry, version }) => `${registry}@${SemVer.format(version)}`)),
                Effect.fnUntraced(function* (group) {
                    const { registry, version } = Array.headNonEmpty(group);
                    const { distTags, time } = yield* Cache.get(releases, registry);
                    const published = time[SemVer.format(version)] ?? DateTime.makeUnsafe(0);
                    const candidates = Option.match(bounds, { onNone: () => Record.toEntries(distTags), onSome: (versions) => (versions[registry] ?? []).map((text) => ['supported', text] as const) });
                    const newer = candidates
                        .flatMap(([tag, text]) => Option.toArray(Option.all({ tag: Option.some(tag), version: Result.getSuccess(SemVer.parse(text)), published: Record.get(time, text) })))
                        .filter((head) => releaseOrder(head, { version, published }) > 0 && DateTime.isGreaterThanOrEqualTo(head.published, published) && (Option.isSome(bounds) || Option.isSome(newestRelease([{ version, published }, head], version))))
                        .toSorted(Order.flip(releaseOrder));
                    const head = yield* Effect.findFirst(
                        newer,
                        Effect.fnUntraced(function* (candidate) {
                            const release = [registry, SemVer.format(candidate.version)] as const;
                            const { deprecated, dependencies = {} } = yield* Cache.get(manifests, release);
                            return deprecated === undefined && (yield* isPublished(dependencies, HashSet.make(release)));
                        }),
                    );
                    return Array.cartesian(group, Option.toArray(head));
                }),
                { concurrency: 'unbounded' },
            );
            const moves = movesByPin.flat();
            const direct = new Map(moves.map(([pin, head]) => [pin.token, `${pin.aliasPrefix}${SemVer.format(head.version)}`] as const));
            const movedReleases = Array.dedupe(moves.map(([{ registry }, { version }]) => [registry, SemVer.format(version)] as const));
            const newManifests = yield* Effect.forEach(movedReleases, (release) => Cache.get(manifests, release), { concurrency: 'unbounded' });
            const dependenciesByName = Map.groupBy(
                newManifests.flatMap(({ dependencies = {} }) => dependencyPins(dependencies)),
                Struct.get('registry'),
            );
            const patchMoves = rows
                .flatMap(({ kind, key }) => (kind === 'patch' ? Option.toArray(scalar(key)) : []))
                .flatMap((name) => {
                    const at = name.lastIndexOf('@');
                    const packageName = name.slice(0, at);
                    const before = at > 0 ? Result.getSuccess(SemVer.parse(name.slice(at + 1))) : Option.none<SemVer.SemVer>();
                    return Option.toArray(before).flatMap((current) => {
                        const candidates = (dependenciesByName.get(packageName) ?? []).filter(({ version }) => SemVer.Order(version, current) > 0 && version.major === current.major && (current.major > 0 || version.minor === current.minor));
                        return Array.match(candidates, { onEmpty: () => [], onNonEmpty: (list) => [[name, Array.max(list, Order.mapInput(SemVer.Order, Struct.get('version')))] as const] });
                    });
                });
            const selectors = new Map(
                [...patchMoves, ...moves.map(([pin, { version }]) => [`${pin.registry}@${SemVer.format(pin.version)}`, { registry: pin.registry, version }] as const)].map(([before, { registry, version }]) => {
                    const versionText = SemVer.format(version);
                    return [before, { suffix: before.slice(before.lastIndexOf('@')), version: versionText, selector: `${registry}@${versionText}` }] as const;
                }),
            );
            const catalogs = Map.groupBy(
                moves.filter(([pin]) => pin.kind === 'catalog'),
                ([pin]) => pin.name,
            );
            const changes = rows
                .flatMap((row) => {
                    const edit = (token: CST.Token, revise: (previous: string) => Option.Option<string>) =>
                        scalar(token).pipe(
                            Option.flatMap((previous) => Option.map(revise(previous), (value) => ({ ...row, token, previous, value }))),
                            Option.toArray,
                        );
                    return Match.value(row.kind).pipe(
                        Match.whenOr('catalog', 'dependency', (kind) =>
                            edit(row.token, (previous) =>
                                Option.orElse(Option.fromUndefinedOr(direct.get(row.token)), () =>
                                    Option.gen(function* () {
                                        const { registry, range, type, aliasPrefix } = yield* parse(row.name, previous);
                                        const eligible = kind === 'catalog' ? type === 'range' && range.startsWith('^') : row.outside;
                                        const before = yield* Result.getSuccess(SemVer.parse(kind === 'catalog' ? range.slice(1) : range));
                                        const [, { version }] = yield* Option.fromUndefinedOr(eligible ? catalogs.get(row.name)?.findLast(([entry, head]) => entry.registry === registry && Order.isLessThan(SemVer.Order)(before, head.version)) : undefined);
                                        const next = kind === 'catalog' && SemVer.isPrerelease(version) ? `${pipe(version, SemVer.release, SemVer.format)}-0` : SemVer.format(version);
                                        return `${aliasPrefix}${kind === 'catalog' ? '^' : ''}${next}`;
                                    }),
                                ),
                            ),
                        ),
                        Match.when('override', () => edit(row.key, (previous) => Option.some(previous.replaceAll(/(?<=^|>)[^>]+(?=>)/gv, (parent) => selectors.get(parent)?.selector ?? parent)))),
                        Match.when('patch', () =>
                            Option.toArray(Option.flatMapNullishOr(scalar(row.key), (key) => selectors.get(key))).flatMap(({ selector, suffix, version }) => [
                                ...edit(row.key, () => Option.some(selector)),
                                ...edit(row.token, (path) => {
                                    const pos = path.lastIndexOf(suffix);
                                    return pos === -1 ? Option.none() : Option.some(`${path.slice(0, pos)}@${version}${path.slice(pos + suffix.length)}`);
                                }),
                            ]),
                        ),
                        Match.orElse(() => []),
                    );
                })
                .filter((edit) => edit.previous !== edit.value);
            yield* Effect.forEach(moves, ([pin, head]) => Console.log(`${pin.name} ${SemVer.format(pin.version)} -> ${SemVer.format(head.version)} (${head.tag}, published ${DateTime.formatIso(head.published)}) in ${pin.file}`), { discard: true });
            yield* Effect.forEach(
                changes.filter((edit) => !direct.has(edit.token)),
                ({ file, previous, value }) => Console.log(`${previous} -> ${value} in ${file}`),
                { discard: true },
            );
            const edits = dryRun ? [] : changes;
            yield* Effect.forEach(edits, ({ token, key, value }) => Effect.sync(() => CST.setScalarValue(token, value, { implicitKey: token === key })), { discard: true });
            const patches = edits
                .filter(({ kind, token, key }) => kind === 'patch' && token !== key)
                .map(({ file, previous, value }) => {
                    const directory = resolve(root, posix.dirname(file));
                    return [resolve(directory, previous), resolve(directory, value)] as const;
                });
            yield* Effect.forEach(Array.dedupe(patches), ([from, to]) => (from === to ? Effect.void : fs.rename(from, to)), { discard: true });
            yield* Effect.forEach(
                new Map(edits.map(({ file, tokens }) => [file, tokens])),
                Effect.fnUntraced(function* ([file, tokens]) {
                    const destination = join(root, file);
                    const staged = yield* fs.makeTempFileScoped({ directory: dirname(destination) });
                    yield* fs.writeFileString(staged, tokens.map((token) => CST.stringify(token)).join(''));
                    yield* fs.rename(staged, destination);
                }, Effect.scoped),
                { discard: true },
            );
            return { moves, outside: Array.dedupe(edits.filter(Struct.get('outside')).map(({ file }) => posix.dirname(file))), failures };
        });
        const registries = Array.dedupe(exactPins.map(Struct.get('registry')));
        const groups = Record.values(aligned).map((globs) => {
            const matches = (name: string) => globs.some((glob) => posix.matchesGlob(name, glob));
            return { members: registries.filter(matches), matches };
        });
        const versionsFrom = (base: string) =>
            UndefinedOr.match(supported, {
                onUndefined: () => Effect.succeed(Record.empty<string, readonly string[]>()),
                onDefined: (source) =>
                    Effect.map(SupportedVersions.read(source, join(base, 'package.json')), ({ versions }) => {
                        const entries = Record.toEntries(versions);
                        const inherited = groups.flatMap(({ members, matches }) => Array.fromNullishOr(entries.findLast(([name]) => matches(name))).flatMap(([, limits]) => members.map((name) => [name, limits] as const)));
                        return { ...Record.fromEntries(inherited), ...versions };
                    }),
            });
        const components = yield* versionsFrom(root);
        const [limitedPins, free] = Array.partition(exactPins, (row) => (Record.has(components, row.registry) ? Result.succeed(row) : Result.fail(row)));
        const freeResult = yield* advance(free, Option.none());
        const limits = yield* Option.match(
            Array.findFirst(freeResult.moves, ([{ registry }]) => registry === supported?.package),
            {
                onNone: () => Effect.succeed(components),
                onSome: ([{ registry }, { version }]) =>
                    Effect.acquireRelease(Effect.tryPromise({ try: () => installPackageToTmpAsync(registry, SemVer.format(version), detectPackageManager(root)), catch: (cause) => new Cause.UnknownError(cause, `${registry}@${SemVer.format(version)} does not install`) }), ({ cleanup }) => Effect.promise(cleanup)).pipe(
                        Effect.flatMap(({ tempDir }) => versionsFrom(tempDir)),
                        Effect.scoped,
                    ),
            },
        );
        const limitedResult = yield* advance(limitedPins, Option.some(limits));
        const relocks = !dryRun && (Array.isReadonlyArrayNonEmpty(freeResult.moves) || Array.isReadonlyArrayNonEmpty(limitedResult.moves));
        const outsideLocks = Array.dedupe([...freeResult.outside, ...limitedResult.outside]).map((folder) => ['npm', 'install', '--package-lock-only', '--prefix', folder] as const);
        yield* Effect.forEach([...(relocks ? lockCommands : []), ...outsideLocks], (argv) => runProcess(argv, { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        const failures = [...freeResult.failures, ...limitedResult.failures];
        yield* Array.isReadonlyArrayNonEmpty(failures) ? Effect.fail(failures) : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgradeExecutor };
