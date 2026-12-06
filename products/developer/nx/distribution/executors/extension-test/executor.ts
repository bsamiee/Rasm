import { executor, spawn } from '@rasm/nx/runtime';
import { Cause, Config, Console, Effect, FileSystem, Path, Record, Schema } from 'effect';
import { BlenderMode, BLENDER_TEST_SUPPORT, find, route } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        manifest: Schema.String.annotate({ description: 'Workspace-relative path to the manifest of the extension under test' }),
        workspace: Schema.String.annotate({ description: 'Workspace-relative path to the uv root of the pytest project' }),
        mode: BlenderMode.annotate({ description: 'Runs background cases, visible UI cases, or background benchmarks' }),
    }).annotate({ description: 'Runs pytest outside Blender against the enabled extension archive in isolated Blender processes' }),
    function* ({ manifest, mode, workspace, __unparsed__: words }, context) {
        const { project, projectGraph, root } = context;
        const [fs, path, destination] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Config.String('BLENDER_TEST_ARTIFACTS').pipe(Config.withDefault('.artifacts/blender'))]);
        const declared = path.resolve(root, manifest);
        const cases = path.resolve(root, project.data.root);
        const { name: extension, version } = yield* fs.readFileString(declared).pipe(
            Effect.flatMap((text) => route(text, manifest)),
            Effect.flatMap(Effect.fromOption),
        );
        const [build, ...other] = yield* find(context, ({ foreign, name, packed, version: built }) => (packed && foreign !== true && name === extension && built === version ? true : undefined));
        if (other.length > 0) {
            return yield* new Cause.UnknownError(
                [build, ...other].map(([{ at }]) => at),
                `${project.name} found multiple ${extension} ${version} archives for this platform`,
            );
        }
        const [{ at }] = build;
        const runner = yield* Effect.fromNullishOr(Record.values(projectGraph.nodes).find(({ data }) => data.root === BLENDER_TEST_SUPPORT)).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${BLENDER_TEST_SUPPORT} is not a uv workspace member`)));
        const directory = path.resolve(root, destination, project.name, mode);
        yield* fs.makeDirectory(directory, { recursive: true });
        const artifacts = yield* fs.makeTempDirectory({ directory });
        yield* Console.log(`Blender test artifacts: ${artifacts}`);
        const support = path.join(root, BLENDER_TEST_SUPPORT);
        const stdout = yield* spawn(
            ['uv', 'run', '--locked', '--no-active', '--isolated', '--project', path.join(root, workspace), '--package', runner.name, '--no-default-groups', '--group', 'test', 'python', '-I', '-m', 'pytest', path.join(support, 'installed.py'), '--junitxml', path.join(artifacts, 'pytest.xml'), ...words],
            {
                cwd: root,
                env: {
                    PYTEST_ADDOPTS: '',
                    PYTEST_PLUGINS: '',
                    RASM_BLENDER_ARTIFACTS: artifacts,
                    RASM_BLENDER_ARCHIVE: at,
                    RASM_BLENDER_BUILD: path.join(root, '.config', 'blender-build.toml'),
                    RASM_BLENDER_CASES: cases,
                    RASM_BLENDER_CONSUMER: path.dirname(declared) === cases ? '1' : '0',
                    RASM_BLENDER_MODE: mode,
                },
            },
        );
        yield* Console.log(stdout.trim());
        if ((yield* fs.glob('*/result.json', { root: artifacts })).length === 0) {
            return yield* new Cause.NoSuchElementError(`${project.name} completed without a Blender case result in ${artifacts}`);
        }
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
