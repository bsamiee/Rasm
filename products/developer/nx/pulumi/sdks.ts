import { join } from 'node:path';
import { run } from '@rasm/process/child/run';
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
                    return Effect.andThen(run(['pulumi', 'package', 'gen-sdk', `${source}@${version}`, '--language', PulumiProject.language, '--local', '--out', output, '--', ...parameters], { cwd: stage }), run(['node', '--run', 'postinstall'], { cwd: join(output, PulumiProject.language) }));
                },
                { concurrency: 'unbounded', discard: true },
            ),
    },
});
