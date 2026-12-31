import { join } from 'node:path';
import { runProcess } from '@rasm/process/run';
import { Effect, FileSystem, Record } from 'effect';
import { PulumiProject } from '#/project';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const sdks = ({ packages }: { readonly packages: typeof PulumiProject.Packages.Type }) => ({
    [PulumiProject.sdks]: {
        make: (_: object, stage: string) =>
            Effect.forEach(
                Record.toEntries(packages),
                Effect.fnUntraced(function* ([name, { source, version, parameters = [] }]) {
                    const output = join(stage, PulumiProject.sdks, name);
                    const sdk = join(output, PulumiProject.language);
                    yield* runProcess(['pulumi', 'package', 'gen-sdk', `${source}@${version}`, '--language', PulumiProject.language, '--local', '--out', output, '--', ...parameters], { cwd: stage });
                    yield* runProcess(['node', '--run', 'postinstall'], { cwd: sdk });
                    yield* FileSystem.FileSystem.use((fs) => fs.remove(join(sdk, '.gitignore'), { force: true }));
                }),
                { concurrency: 'unbounded', discard: true },
            ),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default sdks;
