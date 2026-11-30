import { Dry, newest } from '@rasm/nx/release';
import { dried, executor, spawned } from '@rasm/nx/runtime';
import { Array, Effect, Option, Path, Record, Result, Schema, SchemaGetter, SemVer } from 'effect';
import { CRATES_IO, indexed, listed } from '#/registry';
import { decoded, MANIFEST } from '#/workspace';

// --- [MODELS] --------------------------------------------------------------------------

const Upgrade = Schema.Struct({
    ...Dry.fields,
    cwd: Schema.String.annotate({ description: 'Cargo workspace root, relative to the Nx workspace root' }),
}).annotate({
    title: 'Upgrade',
    description:
        'Moves every dependency requirement of a Cargo workspace to its newest release with cargo upgrade --incompatible allow, then each crates.io requirement on a stable release to the newest prerelease above it with cargo upgrade --package <crate>@<version>, then the lock with cargo update; a prerelease counts where it names no commit build and was published at or after the newest stable release, as cargo upgrade follows prereleases only from a requirement already on one',
});
const Dependencies = Schema.fromJsonString(Schema.Struct({ packages: Schema.Array(Schema.Struct({ dependencies: Schema.Array(Schema.Struct({ name: Schema.String, req: Schema.String, source: Schema.NullOr(Schema.String) })) })) }));
const Row = Schema.Struct({ version: Schema.optionalKey(Schema.String), package: Schema.optionalKey(Schema.String), path: Schema.optionalKey(Schema.String), git: Schema.optionalKey(Schema.String), registry: Schema.optionalKey(Schema.String) });
const Shared = Schema.Struct({
    workspace: Schema.Struct({
        dependencies: Schema.Record(Schema.String, Schema.Union([Schema.String.pipe(Schema.decodeTo(Row, { decode: SchemaGetter.transform((version) => ({ version })), encode: SchemaGetter.transform((row) => row.version ?? '*') })), Row])).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ dependencies: {} }))),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Upgrade, function* ({ cwd: root, dryRun }, context) {
    const [path, dry] = yield* Effect.all([Path.Path, dried(dryRun)]);
    const words = dry ? ['--dry-run'] : [];
    const cwd = path.resolve(context.root, root);
    const shell = { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
    yield* spawned(['cargo', 'upgrade', '--incompatible', 'allow', ...words], shell);
    const [{ packages }, { workspace }] = yield* Effect.all([Effect.flatMap(spawned(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd }), Schema.decodeEffect(Dependencies)), decoded(Shared, path.join(cwd, MANIFEST))]);
    const shared = Record.filterMap(workspace.dependencies, (row, key) => (row.version === undefined || row.path !== undefined || row.git !== undefined || row.registry !== undefined ? Result.failVoid : Result.succeed({ name: row.package ?? key, req: row.version })));
    const required = Array.groupBy([...packages.flatMap(({ dependencies }) => dependencies.filter(({ source }) => source === CRATES_IO.source)), ...Object.values(shared)], ({ name }) => name);
    const stable = Record.keys(Record.filter(required, (rows) => rows.every(({ req }) => !req.includes('-') && !req.startsWith('='))));
    const found = yield* Effect.forEach(
        stable,
        Effect.fnUntraced(function* (name) {
            const releases = yield* indexed(name, { cwd });
            const offered = releases.filter(({ yanked }) => !yanked);
            return Option.flatMap(
                listed(releases, (version) => !SemVer.isPrerelease(version)),
                (current) => newest(current, offered),
            );
        }),
        { concurrency: 'unbounded' },
    );
    const specs = Array.getSomes(Array.zipWith(stable, found, (name, release) => Option.map(release, ({ version }) => `${name}@${SemVer.format(version)}`)));
    yield* Array.match(specs, {
        onEmpty: () => Effect.void,
        onNonEmpty: (selected) => spawned(['cargo', 'upgrade', '--incompatible', 'allow', ...selected.flatMap((spec) => ['--package', spec]), ...words], shell),
    });
    yield* spawned(['cargo', 'update', ...words], shell);
    return { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Upgrade };
