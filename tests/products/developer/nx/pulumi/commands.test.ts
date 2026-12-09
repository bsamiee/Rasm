import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const RECORDING = "import { writeFileSync } from 'node:fs';\nwriteFileSync(new URL('ran.json', import.meta.url), JSON.stringify({ cwd: process.cwd(), argv: process.argv.slice(2) }));\n";
const PROGRAM = {
    'package.json': '{"name":"root","workspaces":["packages/*"]}',
    'packages/infra/package.json': Formatter.formatJson({ name: 'infra', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*' }, nx: { metadata: { pulumi: { hosts: { config: 'hosting.config.ts' } } } } }),
    'packages/infra/stacks.mjs': RECORDING,
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('program runs', () => {
    it.for([
        { case: 'install of a program', files: PROGRAM, project: 'infra', target: 'install', program: 'infra', cwd: 'infra', argv: ['install'] },
        { case: 'dry-run of a program', files: PROGRAM, project: 'infra', target: 'dry-run', program: 'infra', cwd: 'infra', argv: ['deploy', '--operation=preview'] },
        { case: 'deploy of a package a program hosts', files: { ...PROGRAM, 'packages/site/package.json': '{"name":"site"}', 'packages/site/hosting.config.ts': 'export default {};\n' }, project: 'site', target: 'deploy', program: 'infra', cwd: 'site', argv: ['deploy'] },
        {
            case: 'deploy of a program whose path the shell would split',
            files: { ...PROGRAM, 'packages/infra/package.json': Formatter.formatJson({ name: 'infra', bin: './my stacks.mjs', dependencies: { '@pulumi/pulumi': '*' } }), 'packages/infra/my stacks.mjs': RECORDING },
            project: 'infra',
            target: 'deploy',
            program: 'infra',
            cwd: 'infra',
            argv: ['deploy'],
        },
    ])('$case runs the program of packages/$program in packages/$cwd with $argv', async ({ files, project, target, program, cwd, argv }, { workspace }) => {
        const graph = await workspace.write(files).graph(pulumi);

        const { success } = await workspace.run({ graph, project, target });

        expect(success).toBe(true);
        expect(readFileSync(join(workspace.root, 'packages', program, 'ran.json'), 'utf-8')).toBe(Formatter.formatJson({ cwd: join(workspace.root, 'packages', cwd), argv }));
    });

    it('drops parallelism: false on dry-run while keeping install and deploy serialized', async ({ workspace }) => {
        const graph = await workspace.write({ ...PROGRAM, 'packages/site/package.json': '{"name":"site"}', 'packages/site/hosting.config.ts': 'export default {};\n' }).graph(pulumi);

        const infraTargets = graph.nodes['infra']?.data.targets;
        const siteTargets = graph.nodes['site']?.data.targets;

        expect([infraTargets?.['install']?.parallelism, infraTargets?.['deploy']?.parallelism, infraTargets?.['dry-run']?.parallelism]).toStrictEqual([false, false, true]);
        expect([siteTargets?.['install']?.parallelism, siteTargets?.['deploy']?.parallelism, siteTargets?.['dry-run']?.parallelism]).toStrictEqual([false, false, true]);
    });
});
