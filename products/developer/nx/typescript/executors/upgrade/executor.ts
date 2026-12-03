import { createRequire } from 'node:module';
import { join } from 'node:path';
import { readJsonFile } from '@nx/devkit';
import { getCatalogManager } from '@nx/devkit/internal';
import { executor, spawn } from '@rasm/nx/runtime';
import { Array, Boolean, Cause, Console, DateTime, Effect, FileSystem, Filter, flow, Match, Option, Order, Predicate, Record, Result, Schema, SemVer, Struct } from 'effect';
import npa from 'npm-package-arg';
import { fetchRegistryMetadata } from 'nx/src/utils/min-release-age/packument';
import { packageRegistryView, parseRegistryViewJson } from 'nx/src/utils/package-manager';
import { CST, Parser } from 'yaml';

// --- [MODELS] --------------------------------------------------------------------------

const Releases = Schema.Struct({ distTags: Schema.Record(Schema.String, Schema.String), time: Schema.Record(Schema.String, Schema.DateTimeUtcFromString) });
const Release = Schema.Struct({ deprecated: Schema.optionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (map: CST.Token | undefined) => {
    const items: readonly CST.CollectionItem[] = CST.isCollection(map) ? map.items : [];
    return items.flatMap(({ key, value }) => (value === undefined ? [] : Array.fromNullishOr(CST.resolveAsScalar(key)).map(({ value: name }) => ({ name, token: value }))));
};

const select = (token: CST.Token | undefined): ReturnType<typeof read> =>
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints each move and writes nothing, as NX_DRY_RUN=true does' }).pipe(Schema.optionalKey),
        lock: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Commands moving the lockfile after a pin moves, run in order from the workspace root' }),
        supported: Schema.Record(
            Schema.String,
            Schema.Struct({
                package: Schema.String.annotate({ description: 'Installed package listing the versions it supports, resolved from the workspace root' }),
                file: Schema.String.annotate({ description: 'JSON file inside that package, or inside its optional dependency installed for this platform' }),
                path: Schema.Array(Schema.String).annotate({ description: 'Keys from the file root to the object holding one key per supported version' }),
            }),
        ).annotate({ description: 'Pinned names, as a catalog or manifest spells them, whose moves stay among the versions an installed package lists in place of the dist-tag heads' }),
    }).annotate({
        title: 'Upgrade',
        description:
            "Moves every exact version a catalog or a package manifest of the workspace pins, npm: aliases included, to the newest of the package's undeprecated dist-tag heads, or of the versions an installed package lists for a supported name, among those published at or after the pinned version, ranked by release, then stable before prerelease, then publish time, ranges staying as floors, then moves the lockfile with the lock commands",
    }),
    function* ({ dryRun, lock, supported }, { root, projectsConfigurations }) {
        const fs = yield* FileSystem.FileSystem;
        const bounds = yield* Effect.all(
            Record.map(
                supported,
                Effect.fnUntraced(function* ({ package: owner, file, path }) {
                    const document = yield* Effect.try({
                        try: () => {
                            const { resolve } = createRequire(createRequire(join(root, 'package.json')).resolve(`${owner}/package.json`));
                            const { optionalDependencies = {} } = readJsonFile<{ readonly optionalDependencies?: object }>(resolve('./package.json'));
                            const held = Array.filterMap(
                                [`./${file}`, ...Object.keys(optionalDependencies).map((name) => `${name}/${file}`)],
                                Filter.try((specifier) => resolve(specifier)),
                            );
                            return readJsonFile<object>(Array.getUnsafe(held, 0));
                        },
                        catch: (cause) => new Cause.UnknownError(cause, `${owner} and its installed optional dependencies hold no ${file}`),
                    });
                    const listing = path.reduce<unknown>((node, key) => (Predicate.hasProperty(node, key) ? node[key] : undefined), document);
                    return Predicate.isObject(listing) ? Object.keys(listing).map((version) => [owner, version] as const) : yield* new Cause.UnknownError(document, `${file} of ${owner} holds no object at ${path.join('.')}`);
                }),
            ),
        );
        const files = yield* Effect.filter(Array.dedupe([...(getCatalogManager(root)?.getCatalogDefinitionFilePaths() ?? []), ...Object.values(projectsConfigurations.projects).map((project) => join(project.root, 'package.json'))]), (file) => fs.exists(join(root, file)));
        const opened = yield* Effect.forEach(files, (file) => Effect.map(fs.readFileString(join(root, file)), (text) => ({ file, tokens: [...new Parser().parse(text)] })));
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
        const ranked = Order.mapInput(Order.Tuple([SemVer.Order, Boolean.Order, DateTime.Order]), ({ version, published }: { readonly version: SemVer.SemVer; readonly published: DateTime.Utc }) => [SemVer.release(version), !SemVer.isPrerelease(version), published] as const);
        const [moved, failures] = yield* Effect.partition(
            Object.values(Array.groupBy(pinned, ({ name, spelled, version }) => `${name}@${spelled}${SemVer.format(version)}`)),
            Effect.fnUntraced(function* (pins) {
                const { name, registry, version } = Array.headNonEmpty(pins);
                const unanswered = (cause: unknown) => new Cause.UnknownError(cause, `The registry answers no releases of ${registry}`);
                const { distTags, time } = yield* Effect.tryPromise({ try: () => fetchRegistryMetadata(registry), catch: unanswered }).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Releases)));
                const pin = { version, published: time[SemVer.format(version)] ?? DateTime.makeUnsafe(0) };
                const heads = (bounds[name] ?? Record.toEntries(distTags)).flatMap(([tag, text]) => Option.toArray(Option.all({ tag: Option.some(tag), version: Result.getSuccess(SemVer.parse(text)), published: Record.get(time, text) })));
                const newer = heads.filter((head) => ranked(head, pin) > 0 && DateTime.isGreaterThanOrEqualTo(head.published, pin.published)).toSorted(Order.flip(ranked));
                const newest = yield* Effect.findFirst(newer, (head) =>
                    Effect.tryPromise({ try: () => packageRegistryView(registry, SemVer.format(head.version), ['deprecated', 'version', '--json']), catch: unanswered }).pipe(
                        Effect.map(parseRegistryViewJson),
                        Effect.flatMap(Schema.decodeUnknownEffect(Release)),
                        Effect.map(flow(Struct.get('deprecated'), Predicate.isUndefined)),
                    ),
                );
                return Array.cartesianWith(pins, Option.toArray(newest), (row, head) => ({ ...row, head }));
            }),
            { concurrency: 16 },
        );
        const moves = moved.flat();
        yield* Effect.forEach(moves, ({ file, name, version, head }) => Console.log(`${name} ${SemVer.format(version)} -> ${SemVer.format(head.version)} (${head.tag}, published ${DateTime.formatIso(head.published)}) in ${file}`), { discard: true });
        yield* Effect.forEach(moves, ({ token, spelled, head }) => Effect.sync(() => CST.setScalarValue(token, `${spelled}${SemVer.format(head.version)}`)), { discard: true });
        const written = dryRun ? [] : [...new Map(moves.map(({ file, tokens }) => [file, tokens]))];
        yield* Effect.forEach(written, ([file, tokens]) => fs.writeFileString(join(root, file), tokens.map((token) => CST.stringify(token)).join('')), { discard: true });
        yield* Effect.forEach(written.length === 0 ? [] : lock, (argv) => spawn(argv, { cwd: root, stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* failures.length === 0 ? Effect.void : Effect.fail(failures);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
