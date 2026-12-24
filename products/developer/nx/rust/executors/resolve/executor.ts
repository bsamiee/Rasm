import { basename, join, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { hashArray } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Order, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import { CargoConfig } from '#/cargo-config';

// --- [VALUES] --------------------------------------------------------------------------

const PKG_ID = /^(?<kind>[^#+]+)\+(?<location>[^#]+)#(?:(?<name>[^@]+)@)?(?<version>[^@]+)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Lock = Schema.Struct({ package: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'version'], Schema.String), ...Struct.Record(['source', 'checksum'], Schema.optionalKey(Schema.String)) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) });
const Manifest = Schema.Struct({ profile: Schema.optionalKey(Schema.Unknown), workspace: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) });
const Unit = Schema.Struct({
    pkg_id: Schema.String,
    target: Schema.Struct({ kind: Schema.Array(Schema.String), crate_types: Schema.Array(Schema.String), name: Schema.String, edition: Schema.String }),
    profile: Schema.Unknown,
    platform: Schema.NullOr(Schema.String),
    mode: Schema.String,
    features: Schema.Array(Schema.String),
    dependencies: Schema.Array(Schema.Struct({ index: Schema.Int, extern_crate_name: Schema.String, ...Struct.Record(['public', 'noprelude', 'nounused'], Schema.optionalKey(Schema.Boolean)) })),
});
const UnitGraph = Schema.fromJsonString(Schema.Struct({ roots: Schema.Array(Schema.Int), units: Schema.Array(Unit) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const lockKey = (name: string, version: string, source: string | undefined) => `${name}\0${version}\0${source === undefined ? '' : Array.headNonEmpty(String.split(source, '#'))}`;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const resolveUnits = executor(
    Schema.Struct({ cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }), outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root holding a digest per crate folder and feature set' }) }).annotate({
        description: 'Digests the packages, revisions, features, and platforms Cargo compiles into each crate',
    }),
    function* ({ cwd, outputDir }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const directory = resolve(root, cwd);
        const output = resolve(root, outputDir);
        const config = yield* CargoConfig.load(root, cwd, (at) => NxWorkspace.read(resolve(root, at)));
        const [lock, { profile, workspace = {} }, graphs] = yield* Effect.all(
            [
                fs.readFileString(resolve(root, config.lockfile)).pipe(Effect.flatMap(NxWorkspace.decode(Lock, config.lockfile, { parse: Toml.parse }))),
                NxWorkspace.decodeFile(Manifest, posix.join(cwd, 'Cargo.toml'), { root, parse: Toml.parse }),
                Effect.forEach(
                    Record.toEntries({ product: [], development: ['--all-targets'] }),
                    ([features, targets]) =>
                        run(['cargo', 'build', '--unit-graph', '-Zunstable-options', '--workspace', ...targets, '--all-features', '--locked'], { cwd: directory }).pipe(
                            Effect.flatMap(({ stdout, subject }) => NxWorkspace.decode(UnitGraph, subject)(stdout)),
                            Effect.map((graph) => [features, graph] as const),
                        ),
                    { concurrency: 'unbounded' },
                ),
                fs.makeDirectory(output, { recursive: true }),
            ],
            { concurrency: 'unbounded' },
        );
        const shared = hashObject({ profile, workspace: Struct.omit(workspace, ['default-members', 'dependencies', 'exclude', 'members', 'metadata']) });
        const locked = new Map(
            Array.map(
                [...Map.groupBy(lock.package, ({ name, version, source }) => lockKey(name, version, source))],
                ([key, group]) =>
                    [
                        key,
                        Array.sortWith(
                            group.map(({ source, checksum }) => ({ source: source ?? null, checksum })),
                            ({ source, checksum }) => `${source ?? ''}\0${checksum ?? ''}`,
                            Order.String,
                        ),
                    ] as const,
            ),
        );
        const digest = Effect.fnUntraced(function* ([features, { roots, units }]: readonly [string, typeof UnitGraph.Type]) {
            const parsedUnits = yield* Effect.forEach(units, ({ pkg_id: id }) => {
                const groups = PKG_ID.exec(id)?.groups;
                const kind = groups?.['kind'] ?? '';
                const location = groups?.['location'] ?? '';
                const version = groups?.['version'] ?? '';
                const url = location === '' ? null : URL.parse(location);
                const filePath = kind === 'path' && url?.protocol === 'file:' ? UndefinedOr.liftThrowable(fileURLToPath)(url) : undefined;
                const urlBasename = Option.fromNullishOr(url).pipe(
                    Option.flatMap((parsed) => Option.fromUndefinedOr(UndefinedOr.liftThrowable(decodeURIComponent)(posix.basename(parsed.pathname).replace(/\.git$/v, '')))),
                    Option.getOrUndefined,
                );
                const name = groups?.['name'] ?? (kind === 'path' ? UndefinedOr.map(filePath, basename) : urlBasename);
                const folder = UndefinedOr.map(filePath, (atPath) => NxWorkspace.relativize(root, atPath));
                const fragment = groups?.['name'] === undefined ? version : `${groups['name']}@${version}`;
                return kind !== '' && url !== null && name !== undefined && String.isNonEmpty(name) && String.isNonEmpty(version) && (kind !== 'path' || folder !== undefined)
                    ? Effect.succeed({ kind, name, version, folder, sourceBase: `${kind}+${location}`, pkgId: folder === undefined ? id : `path+${folder}#${fragment}` })
                    : Effect.fail(NxError.of({ _tag: 'Undecodable', files: [id] }, id));
            });
            const unitKeys = yield* Effect.forEach(Array.zip(units, parsedUnits), ([unit, parsed]) =>
                Effect.gen(function* () {
                    const held = yield* parsed.kind === 'path'
                        ? Effect.succeed<unknown>({ name: parsed.name, version: parsed.version, source: null, checksum: undefined })
                        : Effect.fromNullishOr(locked.get(lockKey(parsed.name, parsed.version, parsed.sourceBase))).pipe(
                              Effect.mapBoth({
                                  onFailure: () => NxError.of({ _tag: 'Missing', expected: `Cargo.lock package for ${unit.pkg_id}` }, config.lockfile),
                                  onSuccess: (rows): unknown => (rows.length === 1 ? { name: parsed.name, version: parsed.version, ...rows[0] } : { name: parsed.name, version: parsed.version, entries: rows }),
                              }),
                          );
                    return hashObject({ ...Struct.omit(unit, ['dependencies']), pkg_id: parsed.pkgId, package: held });
                }),
            );
            const unitDigests = units.map((unit, index) => hashObject({ unit: Array.getUnsafe(unitKeys, index), dependencies: unit.dependencies.map(({ index: target, ...edge }) => hashObject({ ...edge, unit: Array.getUnsafe(unitKeys, target) })).toSorted() }));
            const edges = units.flatMap(({ dependencies }, source) => dependencies.map(({ index }) => [source, index] as const));
            const graph = Reach([...units.keys()], edges);
            const crates = Array.groupBy(
                Array.getSomes(
                    roots.map((index) =>
                        Option.fromUndefinedOr(Array.getUnsafe(parsedUnits, index).folder).pipe(
                            Option.filter(NxWorkspace.isContained),
                            Option.map((crate) => ({ crate, index })),
                        ),
                    ),
                ),
                Struct.get('crate'),
            );
            return yield* Effect.forEach(
                Record.toEntries(crates),
                Effect.fnUntraced(function* ([crate, own]) {
                    const folder = resolve(root, join(outputDir, crate));
                    yield* fs.makeDirectory(folder, { recursive: true });
                    const compiled = graph.reach(own.map(Struct.get('index'))).map((index) => Array.getUnsafe(unitDigests, index));
                    const destination = join(folder, features);
                    yield* fs.writeFileString(destination, hashArray([shared, ...compiled.toSorted()]));
                    return destination;
                }),
                { concurrency: 'unbounded' },
            );
        });
        const products = yield* Effect.forEach(graphs, digest, { concurrency: 'unbounded' });
        const retired = Array.difference(
            (yield* fs.glob('**/{product,development}', { root: output })).map((at) => join(output, at)),
            products.flat(),
        );
        yield* Effect.forEach(retired, (at) => fs.remove(at), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveUnits };
