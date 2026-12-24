import { join, posix, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { hashArray } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Record, Schema, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { CargoConfig } from '#/cargo-config';

// --- [TYPES] ---------------------------------------------------------------------------

const Lock = Schema.Struct({ package: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'version'], Schema.String), ...Struct.Record(['source', 'checksum'], Schema.optionalKey(Schema.String)) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) });
const Metadata = Schema.fromJsonString(Schema.Struct({ packages: Schema.Array(Schema.Struct({ ...Struct.Record(['id', 'name', 'version'], Schema.String), source: Schema.NullOr(Schema.String) })) }));
const Manifest = Schema.Struct({ profile: Schema.optionalKey(Schema.Unknown), workspace: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) });
const Unit = Schema.Struct({
    pkg_id: Schema.String,
    target: Schema.Struct({ kind: Schema.Array(Schema.String), crate_types: Schema.Array(Schema.String), name: Schema.String, edition: Schema.String }),
    profile: Schema.Unknown,
    platform: Schema.NullOr(Schema.String),
    mode: Schema.String,
    features: Schema.Array(Schema.String),
    dependencies: Schema.Array(Schema.Struct({ index: Schema.Int, extern_crate_name: Schema.String, ...Struct.Record(['public', 'noprelude'], Schema.optionalKey(Schema.Boolean)) })),
});
const UnitGraph = Schema.fromJsonString(Schema.Struct({ roots: Schema.Array(Schema.Int), units: Schema.Array(Unit) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const lockKey = (name: string, version: string, source: string | null | undefined) => `${name}\0${version}\0${source ?? ''}`;

const packageFolder = (root: string, id: string) => (id.startsWith('path+file://') ? Option.some(NxWorkspace.relativize(root, fileURLToPath(Array.headNonEmpty(String.split(id, '#')).slice('path+'.length)))) : Option.none<string>());

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const resolveUnits = executor(
    Schema.Struct({ cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }), outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root holding a digest per crate folder and feature set' }) }).annotate({
        description: 'Digests the packages, revisions, features, and platforms Cargo compiles into each crate',
    }),
    function* ({ cwd, outputDir }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const directory = resolve(root, cwd);
        const config = yield* CargoConfig.load(root, cwd, (at) => NxWorkspace.read(resolve(root, at)));
        const read = <S extends Schema.Top & { readonly Encoded: string }>(schema: S, args: readonly [command: string, ...flags: readonly string[]]) =>
            run(['cargo', ...args, '--all-features', '--locked'], { cwd: directory, stderr: 'inherit' }).pipe(Effect.flatMap(({ stdout, subject }) => NxWorkspace.decode(schema, subject)(stdout)));
        const [{ packages }, lock, { profile, workspace = {} }] = yield* Effect.all(
            [read(Metadata, ['metadata', '--format-version', '1']), fs.readFileString(resolve(root, config.lockfile)).pipe(Effect.flatMap(NxWorkspace.decode(Lock, config.lockfile, { parse: Toml.parse }))), NxWorkspace.decodeFile(Manifest, posix.join(cwd, 'Cargo.toml'), { root, parse: Toml.parse })],
            { concurrency: 'unbounded' },
        );
        const shared = hashObject({ profile, workspace: Struct.omit(workspace, ['default-members', 'dependencies', 'exclude', 'members', 'metadata']) });
        const checksums = new Map(lock.package.flatMap(({ name, version, source, checksum }) => (checksum === undefined ? [] : [[lockKey(name, version, source), checksum] as const])));
        const packagesById = new Map(packages.map(({ id, name, version, source }) => [id, { name, version, source, checksum: checksums.get(lockKey(name, version, source)) }] as const));
        const output = resolve(root, outputDir);
        yield* fs.makeDirectory(output, { recursive: true });
        const digest = Effect.fnUntraced(function* ([features, targets]: readonly [string, readonly string[]]) {
            const { roots, units } = yield* read(UnitGraph, ['build', '--unit-graph', '-Zunstable-options', '--workspace', ...targets]);
            const unitKeys = units.map((unit) => hashObject({ ...Struct.omit(unit, ['dependencies']), pkg_id: Option.match(packageFolder(root, unit.pkg_id), { onNone: () => unit.pkg_id, onSome: (folder) => `path+${folder}${new URL(unit.pkg_id.slice('path+'.length)).hash}` }), package: packagesById.get(unit.pkg_id) }));
            const unitDigests = units.map((unit, index) => hashObject({ unit: Array.getUnsafe(unitKeys, index), dependencies: unit.dependencies.map(({ index: target, ...edge }) => hashObject({ ...edge, unit: Array.getUnsafe(unitKeys, target) })).toSorted() }));
            const edges = units.flatMap(({ dependencies }, source) => dependencies.map(({ index }) => [source, index] as const));
            const graph = Reach([...units.keys()], edges);
            const crates = Array.groupBy(Array.getSomes(roots.map((index) => Option.map(packageFolder(root, Array.getUnsafe(units, index).pkg_id), (crate) => ({ crate, index })))), Struct.get('crate'));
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
        const products = yield* Effect.forEach(Record.toEntries({ product: [], development: ['--all-targets'] }), digest, { concurrency: 'unbounded' });
        const retired = Array.difference(
            (yield* fs.glob('**/{product,development}', { root: output })).map((at) => join(output, at)),
            products.flat(),
        );
        yield* Effect.forEach(retired, (at) => fs.remove(at), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveUnits };
