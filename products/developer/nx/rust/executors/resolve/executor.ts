import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { hashArray } from '@nx/devkit';
import { hashObject } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Record, Schema, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

const Lock = Schema.Struct({ package: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'version'], Schema.String), ...Struct.Record(['source', 'checksum'], Schema.optionalKey(Schema.String)) })) });
const Manifest = Schema.Struct({ profile: Schema.optionalKey(Schema.Unknown), workspace: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) });
const Unit = Schema.Struct({ pkg_id: Schema.String, platform: Schema.NullOr(Schema.String), mode: Schema.String, features: Schema.Array(Schema.String), dependencies: Schema.Array(Schema.Struct({ index: Schema.Int })) });
const UnitGraph = Schema.fromJsonString(Schema.Struct({ roots: Schema.Array(Schema.Int), units: Schema.Array(Unit) }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const resolveUnits = executor(
    Schema.Struct({
        cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
        lockfile: Schema.NonEmptyString.annotate({ description: 'Cargo lockfile relative to the Nx workspace root' }),
        outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root holding a digest per crate folder and feature set' }),
    }).annotate({ description: 'Digests the packages, checksums, revisions, features, and platforms Cargo compiles into each crate' }),
    function* ({ cwd, lockfile, outputDir }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const directory = resolve(root, cwd);
        const [lock, { profile, workspace = {} }] = yield* Effect.all([NxWorkspace.decodeFile(Lock, lockfile, { root, parse: Toml.parse }), NxWorkspace.decodeFile(Manifest, join(cwd, 'Cargo.toml'), { root, parse: Toml.parse })]);
        const shared = hashObject({ profile, workspace: Struct.omit(workspace, ['dependencies', 'members']) });
        const checksums = new Map<string, string>(lock.package.flatMap(({ name, version, source = '', checksum = source }) => [`${name}@${version}`, version].map((id) => [`${Array.headNonEmpty(String.split(source, '#'))}#${id}`, checksum] as const)));
        yield* fs.remove(resolve(root, outputDir), { recursive: true, force: true });
        const digest = Effect.fnUntraced(function* ([features, targets]: readonly [string, readonly string[]]) {
            const { stdout } = yield* run(['cargo', 'build', '--unit-graph', '-Zunstable-options', '--workspace', ...targets, '--all-features', '--locked'], { cwd: directory, stderr: 'inherit' });
            const { roots, units } = yield* NxWorkspace.decode(UnitGraph, 'cargo build --unit-graph')(stdout.replaceAll(pathToFileURL(root).href, ''));
            const digests = units.map((unit) => hashObject({ ...Struct.omit(unit, ['dependencies']), checksum: checksums.get(unit.pkg_id) }));
            const graph = Reach(
                [...units.keys()],
                units.flatMap(({ dependencies }, source) => dependencies.map(({ index }) => [source, index] as const)),
            );
            const crates = Array.groupBy(roots, (index) => Array.headNonEmpty(String.split(Array.getUnsafe(units, index).pkg_id, '#')).slice('path+'.length));
            yield* Effect.forEach(
                Record.toEntries(crates),
                Effect.fnUntraced(function* ([crate, own]) {
                    const folder = resolve(root, join(outputDir, crate));
                    yield* fs.makeDirectory(folder, { recursive: true });
                    yield* fs.writeFileString(
                        join(folder, features),
                        hashArray([
                            shared,
                            ...graph
                                .reach(own)
                                .map((index) => Array.getUnsafe(digests, index))
                                .toSorted(),
                        ]),
                    );
                }),
                { concurrency: 'unbounded', discard: true },
            );
        });
        yield* Effect.forEach(Record.toEntries({ product: [], development: ['--all-targets'] }), digest, { concurrency: 'unbounded', discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { resolveUnits };
