import { join } from 'node:path';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Config, Effect, FileSystem, Record, Schema } from 'effect';
import { PulumiProject } from '#/project';

// --- [COMPOSITION] ---------------------------------------------------------------------

const codegen = executor(Schema.Struct({ packages: PulumiProject.Packages }).annotate({ description: 'Generates and compiles local Pulumi Node SDKs before publishing them to the project' }), function* ({ packages }, { project, root }) {
    const cwd = join(root, project.data.root);
    const sdks = join(cwd, PulumiProject.sdks);
    const [fs, cache] = yield* Effect.all([FileSystem.FileSystem, Config.NonEmptyString('CACHE_DIR').pipe(Config.map((root) => join(root, 'pulumi')))]);
    yield* fs.makeDirectory(cache, { recursive: true });
    const stage = yield* fs.makeTempDirectoryScoped({ directory: cache, prefix: 'codegen.' });
    const staged = yield* Effect.forEach(
        Record.toEntries(packages),
        Effect.fnUntraced(function* ([name, { source, version, parameters = [] }], index) {
            const output = join(stage, String(index));
            const sdk = join(output, PulumiProject.language);
            yield* run(['pulumi', 'package', 'gen-sdk', `${source}@${version}`, '--language', PulumiProject.language, '--local', '--out', output, '--', ...parameters], { cwd, stdout: 'inherit', stderr: 'inherit' });
            yield* run(['tsc', '--project', 'tsconfig.json', '--declaration', '--declarationMap', 'false', '--sourceMap', 'false'], { cwd: sdk, stdout: 'inherit', stderr: 'inherit' });
            yield* fs.copyFile(join(sdk, 'package.json'), join(sdk, 'bin', 'package.json'));
            return [output, join(sdks, name)] as const;
        }),
        { concurrency: 'unbounded' },
    );
    yield* install(staged);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { codegen };
