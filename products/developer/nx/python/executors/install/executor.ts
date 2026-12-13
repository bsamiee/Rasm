import { resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Schema, Stream } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = executor(
    Schema.Struct({
        cwd: executor.cwd,
        distribution: Schema.NonEmptyString.annotate({ description: 'Distribution name of the uv workspace member' }),
        python: Schema.optionalKey(Schema.NonEmptyString.annotate({ description: 'Python interpreter requirement of the distribution' })),
        local: Schema.Array(Schema.NonEmptyString).annotate({ description: 'Local dependencies to reinstall from the workspace' }),
    }).annotate({ description: 'Installs a Python tool and its dependencies from the locked uv workspace' }),
    function* ({ cwd, distribution, python, local, __unparsed__ }, { root, project }) {
        const directory = resolve(root, cwd);
        const { bytes } = yield* run(['uv', '--color', 'never', 'export', '--locked', '--package', distribution, '--no-default-groups', '--no-emit-project', '--no-editable', '--no-hashes', '--quiet'], { cwd: directory, stderr: 'inherit' });
        yield* run(['uv', 'tool', 'install', '--with-requirements', '-', ...local.flatMap((name) => ['--reinstall-package', name]), ...Array.fromNullishOr(python).flatMap((range) => ['--python', range]), resolve(root, project.data.root), ...__unparsed__], {
            cwd: directory,
            stdin: Stream.make(bytes),
            stdout: 'inherit',
            stderr: 'inherit',
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
