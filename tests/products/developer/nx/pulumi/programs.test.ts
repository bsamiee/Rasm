import { createNodes } from '@rasm/nx-pulumi';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACES = { 'package.json': '{"name":"root","workspaces":["packages/*"]}' };
const PROGRAM = { name: 'infra', bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*' } };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Pulumi programs and the packages running them', () => {
    it.for([
        { case: 'a string bin and @pulumi/pulumi in dependencies', bin: './stacks.mjs', declared: 'dependencies', program: true },
        { case: 'a one-command bin record and @pulumi/pulumi in devDependencies', bin: { stacks: './stacks.mjs' }, declared: 'devDependencies', program: true },
        { case: 'a string bin and no @pulumi/pulumi', bin: './stacks.mjs', declared: undefined, program: false },
        { case: '@pulumi/pulumi and no bin', bin: undefined, declared: 'dependencies', program: false },
        { case: '@pulumi/pulumi and an empty bin record', bin: {}, declared: 'dependencies', program: false },
        { case: '@pulumi/pulumi and a two-command bin record', bin: { up: './stacks.mjs', down: './stacks.mjs' }, declared: 'dependencies', program: false },
    ])('runs a package as a program ($program) where its manifest states $case', async ({ bin, declared, program }, { workspace }) => {
        const manifest = JSON.stringify({ name: 'program', ...(bin === undefined ? {} : { bin }), ...(declared === undefined ? {} : { [declared]: { '@pulumi/pulumi': '*' } }) });

        const graph = await workspace.write({ ...WORKSPACES, 'packages/program/package.json': manifest }).graph({ createNodes });

        expect('deploy--pulumi' in (graph.nodes['program']?.data.targets ?? {})).toBe(program);
    });

    it('runs the program for each package holding at its root the file the program manifest names, where a project.json or the workspaces anchor it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...WORKSPACES,
                'packages/infra/package.json': JSON.stringify({ ...PROGRAM, nx: { metadata: { pulumi: { hosts: 'hosting.config.ts' } } } }),
                'packages/site/package.json': '{"name":"site"}',
                'packages/site/hosting.config.ts': 'export default {};\n',
                'packages/nested/package.json': '{"name":"nested"}',
                'packages/nested/server/hosting.config.ts': 'export default {};\n',
                'packages/dependent/package.json': JSON.stringify({ name: 'dependent', dependencies: { infra: 'workspace:*' } }),
                'packages/silent/package.json': JSON.stringify({ ...PROGRAM, name: 'silent' }),
                'tools/marked/project.json': '{"name":"marked"}',
                'tools/marked/package.json': JSON.stringify({ ...PROGRAM, name: 'marked' }),
                'tools/unlisted/package.json': JSON.stringify({ ...PROGRAM, name: 'unlisted' }),
                'tools/unlisted/hosting.config.ts': 'export default {};\n',
            })
            .graph({ createNodes });

        expect(Object.fromEntries(Object.values(graph.nodes).map(({ data: { root, targets = {} } }) => [root, 'deploy--pulumi' in targets]))).toStrictEqual({
            'packages/infra': true,
            'packages/site': true,
            'packages/nested': false,
            'packages/dependent': false,
            'packages/silent': true,
            'tools/marked': true,
        });
    });

    it('refuses a workspace manifest that is no JSON, naming the decode failure', async ({ workspace }) => {
        const read = workspace.write({ ...WORKSPACES, 'packages/torn/package.json': '{ "name": ' }).graph({ createNodes });

        await expect(read).rejects.toSatisfy(refused(/^Expected a valid JSON string/u));
    });
});
