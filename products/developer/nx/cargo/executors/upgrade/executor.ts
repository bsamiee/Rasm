import { join } from 'node:path';
import { Dry, executor, spawned } from '@rasm/nx/runtime';
import { newest } from '@rasm/nx/versioning';
import { Array, Effect, FileSystem, Option, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { CRATES_IO, indexed, listed } from '#/registry';

// --- [MODELS] --------------------------------------------------------------------------

const Metadata = Schema.fromJsonString(Schema.Struct({ packages: Schema.Array(Schema.Struct({ dependencies: Schema.Array(Schema.Struct({ name: Schema.String, req: Schema.String, source: Schema.NullOr(Schema.String) })) })) }));
const Catalog = Schema.Struct({ workspace: Schema.optionalKey(Schema.Struct({ dependencies: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })) });
const Row = Schema.Union([Schema.String, Schema.Struct({ version: Schema.String, package: Schema.optionalKey(Schema.String), path: Schema.optionalKey(Schema.Never), git: Schema.optionalKey(Schema.Never), registry: Schema.optionalKey(Schema.Never) })]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({ ...Dry.fields, cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root' }) }).annotate({
        title: 'Upgrade',
        description:
            'Moves every dependency requirement of a Cargo workspace to its newest release with cargo upgrade --incompatible allow, then each crates.io requirement on a stable release to the newest prerelease above it with cargo upgrade --package <crate>@<version>, then the lock with cargo update; a prerelease counts where it names no commit build and was published at or after the newest stable release, as cargo upgrade follows prereleases only from a requirement already on one',
    }),
    function* ({ cwd: at, dryRun }, { root }) {
        const [fs, cwd, words] = [yield* FileSystem.FileSystem, join(root, at), dryRun ? ['--dry-run'] : []];
        const shell = { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
        yield* spawned(['cargo', 'upgrade', '--incompatible', 'allow', ...words], shell);
        const { packages } = yield* Effect.flatMap(spawned(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd }), Schema.decodeEffect(Metadata));
        const { workspace } = yield* Effect.flatMap(Effect.fromResult(Toml.parse(yield* fs.readFileString(join(cwd, 'Cargo.toml')))), Schema.decodeUnknownEffect(Catalog));
        const shared = Record.collect(Record.filter(workspace?.dependencies ?? {}, Schema.is(Row)), (name, row) => (Predicate.isString(row) ? { name, req: row } : { name: row.package ?? name, req: row.version }));
        const required = Array.groupBy([...packages.flatMap(({ dependencies }) => dependencies.filter(({ source }) => source === CRATES_IO.source)), ...shared], Struct.get('name'));
        const specs = yield* Effect.forEach(
            Record.keys(Record.filter(required, (rows) => rows.every(({ req }) => !req.includes('-') && !req.startsWith('=')))),
            Effect.fnUntraced(function* (name) {
                const offered = (yield* indexed(name, { cwd })).filter(({ yanked }) => !yanked);
                const current = listed(offered.filter(({ version }) => !SemVer.isPrerelease(version)));
                return Option.map(
                    Option.flatMap(current, (stable) => newest(stable, offered)),
                    ({ version }) => `${name}@${SemVer.format(version)}`,
                );
            }),
            { concurrency: 'unbounded' },
        );
        const selected = Array.getSomes(specs).flatMap((spec) => ['--package', spec]);
        yield* selected.length === 0 ? Effect.void : spawned(['cargo', 'upgrade', '--incompatible', 'allow', ...selected, ...words], shell);
        yield* spawned(['cargo', 'update', ...words], shell);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
