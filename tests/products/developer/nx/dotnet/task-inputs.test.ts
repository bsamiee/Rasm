import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-dotnet';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROJECT = '<Project Sdk="Microsoft.NET.Sdk" />\n';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, task: Parameters<Workspace['hashed']>[0], set: Readonly<Record<string, string>> = {}) => workspace.hashed(task, workspace.environment(set));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('task hashes', () => {
    test.for(['build', 'test'])('hashes in %s each variable an NxEnvironmentInput item names, and no other', async (target, { workspace, report }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report({ 'libs/Lib/Lib.csproj': { test: true, environment: ['HOST_INSTALLER'] } }) }).graph(plugin);

        const first = await hashed(workspace, { graph, project: 'Lib', target }, { HOST_INSTALLER: 'host_1.exe' });
        const next = await hashed(workspace, { graph, project: 'Lib', target }, { HOST_INSTALLER: 'host_2.exe' });
        const unnamed = await hashed(workspace, { graph, project: 'Lib', target }, { HOST_INSTALLER: 'host_1.exe', OTHER_INSTALLER: 'other.exe' });
        const again = await hashed(workspace, { graph, project: 'Lib', target }, { HOST_INSTALLER: 'host_1.exe' });

        expect([first === next, first === unnamed, first === again]).toStrictEqual([false, true, true]);
    });

    test.for(['build', 'check'])('hashes in %s the version of the SDK dotnet resolves', async (target, { workspace, analyzer, report }) => {
        const graph = await workspace.write({ 'libs/Lib/Lib.csproj': PROJECT, ...report({ 'libs/Lib/Lib.csproj': {} }) }).graph(plugin);
        const resolving = (version: string) => {
            writeFileSync(join(analyzer.folder, 'version'), version);
            return hashed(workspace, { graph, project: 'Lib', target });
        };

        const first = await resolving('10.0.100');
        const next = await resolving('11.0.100');
        const again = await resolving('10.0.100');

        expect([first === next, first === again]).toStrictEqual([false, true]);
    });

    test.for([
        { edited: '.globalconfig', text: 'is_global = true\ndotnet_diagnostic.CA1000.severity = none\n', rebuilds: true, retests: false },
        { edited: 'Directory.Build.props', text: '<Project><PropertyGroup><Deterministic>true</Deterministic></PropertyGroup></Project>\n', rebuilds: true, retests: true },
        { edited: 'tests/Tests/Case.cs', text: 'class Case { }\n', rebuilds: true, retests: true },
        { edited: 'libs/Lib/Code.cs', text: 'class Code { }\n', rebuilds: true, retests: false },
        { edited: 'out/Lib/Lib.dll', text: 'lib rebuilt', rebuilds: false, retests: true },
        { edited: 'out/Tests/Tests.dll', text: 'tests rebuilt', rebuilds: false, retests: true },
    ])('hashes in test the binaries the builds wrote and the files loading the test project reads, so editing $edited reruns the build ($rebuilds) and the tests ($retests)', async ({ edited, text, rebuilds, retests }, { workspace, report }) => {
        const before = await workspace
            .write({
                'libs/Lib/Lib.csproj': PROJECT,
                'libs/Lib/Code.cs': 'class Code;\n',
                'tests/Tests/Tests.csproj': PROJECT,
                'tests/Tests/Case.cs': 'class Case;\n',
                'Directory.Build.props': '<Project />\n',
                '.globalconfig': 'is_global = true\n',
                'out/Lib/Lib.dll': 'lib',
                'out/Tests/Tests.dll': 'tests',
                ...report({
                    'libs/Lib/Lib.csproj': { inputs: ['.globalconfig', 'Directory.Build.props'], testInputs: ['Directory.Build.props'], evaluated: { outputs: ['out/Lib'] } },
                    'tests/Tests/Tests.csproj': { test: true, inputs: ['.globalconfig', 'Directory.Build.props'], testInputs: ['Directory.Build.props'], references: [{ root: 'libs/Lib', declared: 'tests/Tests/Tests.csproj', linked: true, namedOutput: false }], evaluated: { outputs: ['out/Tests'] } },
                }),
            })
            .graph(plugin);
        const built = await hashed(workspace, { graph: before, project: 'Tests', target: 'build' });
        const tested = await hashed(workspace, { graph: before, project: 'Tests', target: 'test' });

        const after = await workspace.write({ [edited]: text }).graph(plugin);

        expect([built !== (await hashed(workspace, { graph: after, project: 'Tests', target: 'build' })), tested !== (await hashed(workspace, { graph: after, project: 'Tests', target: 'test' }))]).toStrictEqual([rebuilds, retests]);
    });

    test.for([
        { edited: 'libs/App/Code.cs', changes: true },
        { edited: 'libs/Other/Code.cs', changes: false },
        { edited: 'libs/App/obj/App.AssemblyInfo.cs', changes: false },
    ])('limits build and check hashes to source inputs after editing $edited', async ({ edited, changes }, { workspace, report }) => {
        const file = 'libs/App/App.csproj';
        const bases = ['libs/App/bin', 'libs/App/obj'];
        const before = await workspace.write({ [file]: PROJECT, [edited]: 'class Written;\n', ...report({ [file]: { bases } }) }).graph(plugin);
        const hashes = (graph: typeof before) => Promise.all(['build', 'check'].map((target) => hashed(workspace, { graph, project: 'App', target })));
        const prior = await hashes(before);

        const current = await hashes(await workspace.write({ [edited]: 'class Rewritten;\n' }).graph(plugin));

        expect(current.map((hash, index) => hash !== prior[index])).toStrictEqual([changes, changes]);
    });
});
