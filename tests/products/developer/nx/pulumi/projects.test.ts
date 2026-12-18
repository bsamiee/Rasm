import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect } from 'vitest';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACES = { 'package.json': '{ "name": "root", "workspaces": ["packages/*"] }' };
const PROGRAM = { name: 'infra', bin: './stacks.mjs' };
const PROJECT = '{ "name": "infra", "runtime": "nodejs" }';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.for([
    { package: 'a Pulumi.json beside a string bin', stated: { bin: './stacks.mjs' }, project: true, program: true },
    { package: 'a Pulumi.json beside a one-command bin record', stated: { bin: { stacks: './stacks.mjs' } }, project: true, program: true },
    { package: 'a string bin and @pulumi/pulumi with no Pulumi.json', stated: { bin: './stacks.mjs', dependencies: { '@pulumi/pulumi': '*' } }, project: false, program: false },
    { package: 'a Pulumi.json with no bin', stated: {}, project: true, program: false },
    { package: 'a Pulumi.json beside a two-command bin record', stated: { bin: { up: './stacks.mjs', down: './stacks.mjs' } }, project: true, program: false },
])('runs a package holding $package as a Pulumi program: $program', async ({ stated, project, program }, { workspace }) => {
    const graph = await workspace.write({ ...WORKSPACES, 'packages/program/package.json': Formatter.formatJson({ name: 'program', ...stated }), ...(project && { 'packages/program/Pulumi.json': PROJECT }) }).graph(pulumi);

    expect('deploy' in (graph.nodes['program']?.data.targets ?? {})).toBe(program);
});

it('hosts on a program each project holding at its root the config file the program names', async ({ workspace }) => {
    const graph = await workspace
        .write({
            ...WORKSPACES,
            'packages/infra/package.json': Formatter.formatJson({ ...PROGRAM, nx: { metadata: { pulumi: { appConfig: 'hosting.config.ts' } } } }),
            'packages/infra/stacks.mjs': 'export {};\n',
            'packages/infra/Pulumi.json': PROJECT,
            'packages/site/package.json': '{ "name": "site" }',
            'packages/site/hosting.config.ts': 'export default {};\n',
            'packages/nested/package.json': '{ "name": "nested" }',
            'packages/nested/server/hosting.config.ts': 'export default {};\n',
            'packages/dependent/package.json': Formatter.formatJson({ name: 'dependent', dependencies: { infra: 'workspace:*' } }),
            'packages/silent/package.json': Formatter.formatJson({ ...PROGRAM, name: 'silent' }),
            'packages/silent/Pulumi.json': PROJECT,
            'tools/marked/project.json': '{ "name": "marked" }',
            'tools/marked/package.json': Formatter.formatJson({ ...PROGRAM, name: 'marked' }),
            'tools/marked/Pulumi.json': PROJECT,
            'tools/unlisted/package.json': Formatter.formatJson({ ...PROGRAM, name: 'unlisted' }),
            'tools/unlisted/Pulumi.json': PROJECT,
            'tools/unlisted/hosting.config.ts': 'export default {};\n',
        })
        .graph(pulumi);

    expect(Record.mapEntries(graph.nodes, ({ data: { root, targets = {} } }) => [root, 'deploy' in targets])).toStrictEqual({ 'packages/infra': true, 'packages/site': true, 'packages/nested': false, 'packages/dependent': false, 'packages/silent': true, 'tools/marked': true });
});
