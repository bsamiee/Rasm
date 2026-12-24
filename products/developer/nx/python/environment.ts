import { posix, resolve } from 'node:path';
import process from 'node:process';
import { hashArray } from '@nx/devkit';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { type Array, Effect, type Record, Schema, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const INTERPRETER = ['UV_PYTHON', 'UV_PYTHON_ARCH', 'UV_PYTHON_PREFERENCE'] as const;
const COMPILER = ['CC', 'CXX', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET', 'CMAKE_PREFIX_PATH', 'CPATH', 'HDF5_DIR', 'PKG_CONFIG_PATH', 'CFLAGS', 'CPPFLAGS', 'CXXFLAGS', 'LDFLAGS'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const lockEnv = (locked: boolean) => ({ UV_LOCKED: `${locked}`, UV_FROZEN: `${!locked}` });

// --- [TYPES] ---------------------------------------------------------------------------

class Environment extends Schema.Opaque<Environment>()(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'Folder of the uv workspace, relative to the Nx workspace root' }),
        selection: Schema.Array(Schema.String).annotate({ description: 'uv run options naming the packages and groups to install' }),
        environment: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Folder keeping this selection installed for each toolchain, relative to the Nx workspace root. Without it each run installs its own' }),
        compiled: Schema.Array(NxWorkspace.Platform)
            .annotate({ description: 'Platforms where installing this selection builds a source distribution and reads compiler variables', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        locked: Schema.Boolean.annotate({ description: 'Fails the run where uv.lock no longer matches the manifests', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    }),
) {
    static readonly compiler: readonly string[] = COMPILER;
    static readonly location = ({ environment, compiled }: Pick<Environment, 'compiled'> & { readonly environment?: string | undefined }, variables: NodeJS.ProcessEnv = process.env): string | undefined =>
        UndefinedOr.map(environment, (at) => posix.join(at, hashArray((compiled.some((system) => system === process.platform) ? [...INTERPRETER, ...COMPILER] : INTERPRETER).map((name) => variables[name] ?? ''))));
    static readonly sync = (selected: Pick<Environment, 'project' | 'selection' | 'compiled' | 'locked'> & { readonly environment?: string | undefined }, { root, env, stdio = 'pipe' }: { readonly root: string; readonly env?: Record.ReadonlyRecord<string, string>; readonly stdio?: 'inherit' | 'pipe' }) =>
        UndefinedOr.match(Environment.location(selected, env === undefined ? process.env : { ...process.env, ...env }), {
            onUndefined: () => Effect.void,
            onDefined: (folder) =>
                Effect.scoped(
                    Runtime.hold(`${resolve(root, folder)}.lock`).pipe(
                        Effect.andThen(
                            run(['uv', 'sync', selected.locked ? '--locked' : '--frozen', '--no-active', '--project', '.', ...selected.selection], {
                                cwd: resolve(root, selected.project),
                                env: { ...env, ...lockEnv(selected.locked), UV_PROJECT_ENVIRONMENT: posix.relative(selected.project, folder) },
                                extendEnv: true,
                                stdout: stdio,
                                stderr: stdio,
                            }),
                        ),
                        Effect.asVoid,
                    ),
                ),
        });
    static readonly run = (
        { project, selection, environment, compiled, locked }: Pick<Environment, 'project' | 'selection' | 'compiled' | 'locked'> & { readonly environment?: string | undefined },
        cwd: string,
        variables: NodeJS.ProcessEnv = process.env,
    ): { readonly command: Array.NonEmptyReadonlyArray<string>; readonly env: Record.ReadonlyRecord<string, string> } =>
        UndefinedOr.match(Environment.location({ environment, compiled }, variables), {
            onUndefined: () => ({ command: ['uv', 'run', '--isolated', locked ? '--locked' : '--frozen', '--no-active', '--project', posix.relative(cwd, project) || '.', ...selection], env: { VIRTUAL_ENV: '', ...lockEnv(locked) } }),
            onDefined: (folder) => ({ command: ['uv', 'run', '--no-sync', '--no-active', '--project', posix.relative(cwd, project) || '.'], env: { ...lockEnv(locked), UV_PROJECT_ENVIRONMENT: posix.relative(project, folder) } }),
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Environment };
