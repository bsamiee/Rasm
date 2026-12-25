import { join } from 'node:path';
import { runProcess } from '@rasm/process/run';
import { Effect, Record } from 'effect';
import { PulumiProject } from '#/project';

// --- [EXPORTS] -------------------------------------------------------------------------

export default ({ packages }: { readonly packages: typeof PulumiProject.Packages.Type }) => ({
    [PulumiProject.sdks]: {
        make: (_: object, stage: string) =>
            Effect.forEach(
                Record.toEntries(packages),
                ([name, { source, version, parameters = [] }]) => {
                    const output = join(stage, PulumiProject.sdks, name);
                    return Effect.andThen(runProcess(['pulumi', 'package', 'gen-sdk', `${source}@${version}`, '--language', PulumiProject.language, '--local', '--out', output, '--', ...parameters], { cwd: stage }), runProcess(['node', '--run', 'postinstall'], { cwd: join(output, PulumiProject.language) }));
                },
                { concurrency: 'unbounded', discard: true },
            ),
    },
});
