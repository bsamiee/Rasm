import { posix } from 'node:path';
import process from 'node:process';
import { hashArray } from '@nx/devkit';
import { Effect, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const COMPILER = ['CC', 'CXX', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET', 'CMAKE_PREFIX_PATH', 'CPATH', 'HDF5_DIR', 'PKG_CONFIG_PATH', 'CFLAGS', 'CPPFLAGS', 'CXXFLAGS', 'LDFLAGS'];
const TOOLCHAIN = ['UV_PYTHON', 'UV_PYTHON_ARCH', 'UV_PYTHON_PREFERENCE', ...COMPILER];

// --- [TYPES] ---------------------------------------------------------------------------

class Environment extends Schema.Opaque<Environment>()(
    Schema.Struct({
        project: Schema.NonEmptyString.annotate({ description: 'Folder of the uv workspace, relative to the Nx workspace root' }),
        selection: Schema.Array(Schema.String).annotate({ description: 'uv run options naming the packages and groups to install' }),
        environment: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Folder keeping this selection installed for each toolchain, relative to the Nx workspace root. Without it each run installs its own' }),
        locked: Schema.Boolean.annotate({ description: 'Fails the run where uv.lock no longer matches the manifests', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
    }),
) {
    static readonly compiler: readonly string[] = COMPILER;
    static readonly run = ({ project, selection, environment, locked }: Pick<Environment, 'project' | 'selection' | 'locked'> & { readonly environment?: string | undefined }, cwd: string) => ({
        command: ['uv', 'run', environment === undefined ? '--isolated' : '--exact', locked ? '--locked' : '--frozen', '--no-active', '--project', posix.relative(cwd, project) || '.', ...selection] as const,
        env: environment === undefined ? { VIRTUAL_ENV: '' } : { UV_PROJECT_ENVIRONMENT: posix.relative(project, posix.join(environment, hashArray(TOOLCHAIN.map((name) => process.env[name] ?? '')))) },
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Environment };
