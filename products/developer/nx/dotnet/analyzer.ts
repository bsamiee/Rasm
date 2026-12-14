import { dirname, format, join, parse } from 'node:path';
import { fileURLToPath } from 'node:url';
import { hashArray } from '@nx/devkit';
import { hashFile } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, Schema, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PACKAGED = fileURLToPath(import.meta.resolve('#/analyzer/dist/MsbuildAnalyzer.dll'));
const PROJECT = format({ dir: dirname(dirname(PACKAGED)), name: parse(PACKAGED).name, ext: '.csproj' });
const SOURCES = '{*.csproj,**/*.cs,packages.lock.json}';
const ANCESTOR_CONFIGS = ['Directory.Build.props', 'Directory.Build.targets', 'Directory.Packages.props', 'global.json'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Stamp = Schema.fromJsonString(
    Schema.Struct({
        hash: Schema.NonEmptyString,
        targetPath: Schema.NonEmptyString,
    }),
);

const decodeStamp = Schema.decodeUnknownOption(Stamp);
const encodeStamp = Schema.encodeSync(Stamp);

// --- [OPERATIONS] ----------------------------------------------------------------------

const computeDigest = Effect.fnUntraced(function* (projectDir: string) {
    const fs = yield* FileSystem.FileSystem;
    const files = yield* fs.glob(SOURCES, { root: projectDir });
    const own = files
        .filter((file) => !file.startsWith('obj/') && !file.startsWith('bin/'))
        .toSorted()
        .map((file) => join(projectDir, file));
    const inherited = NxWorkspace.ancestorsOrSelf(projectDir).flatMap((folder) => ANCESTOR_CONFIGS.map((name) => join(folder, name)));
    const { stdout } = yield* run(['dotnet', '--version'], { cwd: projectDir, env: { DOTNET_EnableDiagnostics: '0' } });
    return hashArray([String.trim(stdout), ...Array.dedupe([...own, ...inherited]).map((file) => hashFile(file) ?? '')]);
});

const buildEditable = Effect.fnUntraced(function* (cwd: string) {
    const fs = yield* FileSystem.FileSystem;
    const projectDir = dirname(PROJECT);
    const stampPath = NxWorkspace.dataDirectory(cwd, 'dotnet-analyzer.stamp');
    const [digest, prior] = yield* Effect.all([computeDigest(projectDir), NxWorkspace.read(stampPath)], { concurrency: 'unbounded' });
    const cached = prior.pipe(
        Option.flatMap(decodeStamp),
        Option.filter(({ hash }) => hash === digest),
        Option.map(({ targetPath }) => targetPath),
    );
    const hit = yield* Option.match(cached, {
        onNone: () => Effect.succeed(Option.none<string>()),
        onSome: (targetPath) => Effect.map(fs.exists(targetPath), (present) => (present ? Option.some(targetPath) : Option.none<string>())),
    });
    return yield* Option.match(hit, {
        onSome: Effect.succeed,
        onNone: () =>
            run(['dotnet', 'build', PROJECT, '--configuration', 'Release', '-target:Build', '-property:RunAnalyzers=false', '-getProperty:TargetPath'], { cwd, env: { DOTNET_EnableDiagnostics: '0' } }).pipe(
                Effect.map(({ stdout }) => String.trim(stdout)),
                Effect.tap((targetPath) =>
                    Effect.scoped(
                        fs.makeDirectory(dirname(stampPath), { recursive: true }).pipe(
                            Effect.andThen(fs.makeTempFileScoped({ directory: dirname(stampPath), prefix: '.dotnet-analyzer-' })),
                            Effect.tap((temp) => fs.writeFileString(temp, encodeStamp({ hash: digest, targetPath }))),
                            Effect.flatMap((temp) => fs.rename(temp, stampPath)),
                        ),
                    ),
                ),
            ),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Analyzer = Object.assign((cwd: string) => FileSystem.FileSystem.use((fs) => fs.exists(PROJECT)).pipe(Effect.flatMap((editable) => (editable ? buildEditable(cwd) : Effect.succeed(PACKAGED)))), { packaged: PACKAGED, project: PROJECT, sources: SOURCES });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Analyzer };
