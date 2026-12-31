import { dirname, join, posix, resolve } from 'node:path';
import { hashArray } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Record, Schema, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { CargoConfig } from '#/cargo-config';

// --- [TYPES] ---------------------------------------------------------------------------

const Package = Schema.Struct({ ...Struct.Record(['name', 'version'], Schema.String), source: Schema.NullOr(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed(null))) });
const Lock = Schema.Struct({ package: NxWorkspace.listOf(Schema.Struct({ ...Package.fields, checksum: Schema.optionalKey(Schema.String) })) });
const Manifest = Schema.Struct({ profile: Schema.optionalKey(Schema.Unknown), workspace: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) });
const Metadata = Schema.fromJsonString(Schema.Struct({ packages: Schema.Array(Schema.Struct({ ...Package.fields, ...Struct.Record(['id', 'manifest_path'], Schema.String) })) }));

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const resolveExecutor = executor(
    Schema.Struct({ cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }), outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root holding a digest per crate folder and feature set' }) }).annotate({
        description: 'Digests the packages, revisions, features, and platforms Cargo compiles into each crate',
    }),
    function* ({ cwd, outputDir }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const directory = resolve(root, cwd);
        const output = resolve(root, outputDir);
        const cargo = <A>(schema: Schema.Codec<A, string>, ...args: readonly string[]) => runProcess(['cargo', ...args, '--all-features', '--locked'], { cwd: directory }).pipe(Effect.flatMap(({ stdout, subject }) => NxWorkspace.decode(schema, subject)(stdout)));
        const { lockfile } = yield* CargoConfig.read(root, cwd);
        const [lock, { profile, workspace = {} }, { packages }, graphs] = yield* Effect.all(
            [
                fs.readFileString(resolve(root, lockfile)).pipe(Effect.flatMap(NxWorkspace.decode(Lock, lockfile, { parse: Toml.parse }))),
                NxWorkspace.decodeFile(Manifest, posix.join(cwd, 'Cargo.toml'), { root, parse: Toml.parse }),
                cargo(Metadata, 'metadata', '--format-version', '1'),
                Effect.all(
                    Record.map({ product: [], development: ['--all-targets'] }, (targets) => cargo(UnitGraph, 'build', '--unit-graph', '-Zunstable-options', '--workspace', ...targets)),
                    { concurrency: 'unbounded' },
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const workspaceDigest = hashObject({ profile, workspace: Struct.omit(workspace, ['default-members', 'dependencies', 'exclude', 'members', 'metadata']) });
        const lockRows = Map.groupBy(lock.package, (row) => hashObject(Struct.pick(row, ['name', 'version', 'source'])));
        const identities = new Map(
            packages.map(({ id, manifest_path, ...pkg }) => {
                const folder = pkg.source === null ? NxWorkspace.relativize(root, dirname(manifest_path)) : undefined;
                const checksums = (lockRows.get(hashObject(pkg)) ?? []).map(({ checksum = '' }) => checksum).toSorted();
                return [id, { folder, digest: hashObject({ ...pkg, folder, checksums }) }] as const;
            }),
        );
        const digestFiles = yield* Effect.forEach(
            Record.toEntries(graphs),
            Effect.fnUntraced(function* ([features, { roots, units }]) {
                const compiledUnits = yield* Effect.forEach(units, ({ pkg_id, dependencies, ...unit }) =>
                    Effect.fromNullishOr(identities.get(pkg_id)).pipe(Effect.mapBoth({ onFailure: () => NxError.of({ _tag: 'Missing', expected: `cargo metadata package ${pkg_id}` }, lockfile), onSuccess: ({ folder, digest }) => ({ folder, dependencies, key: hashObject({ ...unit, digest }) }) })),
                );
                const digests = compiledUnits.map(({ key, dependencies }) => hashObject({ key, dependencies: dependencies.map(({ index, ...edge }) => hashObject({ ...edge, key: compiledUnits[index]?.key })).toSorted() }));
                const graph = Traversal(
                    [...units.keys()],
                    units.flatMap(({ dependencies }, source) => dependencies.map(({ index }) => [source, index] as const)),
                );
                return yield* Effect.forEach(
                    [...Map.groupBy(roots, (index) => compiledUnits[index]?.folder)].flatMap(([crate, own]) => (crate !== undefined && NxWorkspace.isContained(crate) ? [{ own, destination: join(output, crate, features) }] : [])),
                    ({ own, destination }) =>
                        fs.makeDirectory(dirname(destination), { recursive: true }).pipe(
                            Effect.andThen(
                                fs.writeFileString(
                                    destination,
                                    hashArray([
                                        workspaceDigest,
                                        ...graph
                                            .reachable(own)
                                            .flatMap((index) => Array.fromNullishOr(digests[index]))
                                            .toSorted(),
                                    ]),
                                ),
                            ),
                            Effect.as(destination),
                        ),
                    { concurrency: 'unbounded' },
                );
            }),
            { concurrency: 'unbounded' },
        );
        const existingDigests = yield* fs.glob('**/{product,development}', { root: output });
        yield* Effect.forEach(
            Array.difference(
                existingDigests.map((file) => join(output, file)),
                digestFiles.flat(),
            ),
            (file) => fs.remove(file),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveExecutor };
