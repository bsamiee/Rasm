import { posix } from 'node:path';
import pulumi from '@rasm/nx-pulumi';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const WORKSPACES = { 'package.json': '{ "name": "root", "workspaces": ["packages/*"] }' };
const PROGRAM = { name: 'infra', main: './stacks.mjs' };
const PROJECT = Formatter.formatJson({ name: PROGRAM.name, runtime: 'nodejs' });

// --- [TESTS] ---------------------------------------------------------------------------

it.for([
    { package: 'a Pulumi.json beside a main module', stated: { main: './stacks.mjs' }, program: true },
    { package: 'a Pulumi.json with no main module', stated: {}, program: false },
])('runs a package holding $package as a Pulumi program: $program', async ({ stated, program }, { workspace }) => {
    const graph = await workspace.write({ ...WORKSPACES, 'packages/program/package.json': Formatter.formatJson({ name: 'program', ...stated }), 'packages/program/Pulumi.json': PROJECT }).graph(pulumi);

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
            'tools/marked/project.json': '{ "name": "marked" }',
            'tools/unlisted/hosting.config.ts': 'export default {};\n',
            ...Object.fromEntries(
                ['packages/silent', 'tools/marked', 'tools/unlisted'].flatMap((root) => [
                    [posix.join(root, 'package.json'), Formatter.formatJson({ ...PROGRAM, name: posix.basename(root) })],
                    [posix.join(root, 'Pulumi.json'), PROJECT],
                ]),
            ),
        })
        .graph(pulumi);

    expect(Record.mapEntries(graph.nodes, ({ data: { root, targets = {} } }) => [root, 'deploy' in targets])).toStrictEqual({ 'packages/infra': true, 'packages/site': true, 'packages/nested': false, 'packages/dependent': false, 'packages/silent': true, 'tools/marked': true });
});
