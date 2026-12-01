import { execFileSync, spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createDependencies, createNodes } from '@rasm/nx-dotnet';
import { targetOptions, type Workspace } from '@rasm/testing/nx';
import { Array, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { it } from '#/analyzer';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCKED = '<RestoreLockedMode>true</RestoreLockedMode>';
const STALE = JSON.stringify({ version: 2, dependencies: { 'net10.0': { Absent: { type: 'Direct', requested: '[1.0.0, )', resolved: '1.0.0', contentHash: 'YWJzZW50' } } } });

// --- [MODELS] --------------------------------------------------------------------------

const Tested = Schema.Struct({ commands: Schema.NonEmptyArray(Schema.Union([Schema.String, Schema.Struct({ command: Schema.String })])) }).annotate({ description: 'The commands of test--dotnet, its restore first' });
const Upgraded = Schema.Struct({ cwd: Schema.String, commands: Schema.NonEmptyArray(Schema.Struct({ apply: Schema.NonEmptyArray(Schema.String) })) }).annotate({ description: 'The commands of upgrade--dotnet, its restore last' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const written = (stated: string) => ({
    'Workspace.slnx': '<Solution>\n  <Project Path="tests/App/App.csproj" />\n</Solution>\n',
    'tests/App/App.csproj': `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n    <IsTestProject>true</IsTestProject>\n    <RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>\n    <TreatWarningsAsErrors>true</TreatWarningsAsErrors>\n    ${stated}\n  </PropertyGroup>\n</Project>\n`,
    'tests/App/packages.lock.json': STALE,
});

const stale = (workspace: Workspace) => readFileSync(join(workspace.root, 'tests/App/packages.lock.json'), 'utf-8').includes('Absent');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('test--dotnet', () => {
    it.for([
        { case: 'RestoreLockedMode', stated: LOCKED, restored: { refused: true, stale: true } },
        { case: 'no RestoreLockedMode', stated: '', restored: { refused: false, stale: false } },
    ])('restores a project stating $case over a stale lock file as the project itself restores, $restored', async ({ stated, restored }, { workspace }) => {
        const graph = await workspace.write(written(stated)).graph({ createNodes, createDependencies });
        const { commands } = await targetOptions(Tested, graph, 'App', 'test--dotnet');
        const [restore] = commands;

        const { stdout } = spawnSync(...workspace.spawned('sh', ['-c', typeof restore === 'string' ? restore : restore.command], { cwd: join(workspace.root, 'tests/App'), encoding: 'utf-8' }));

        expect({ refused: /error NU1004/u.test(stdout), stale: stale(workspace) }).toStrictEqual(restored);
    });
});

describe('upgrade--dotnet', () => {
    it('rewrites the lock file of a project restoring in locked mode, with no warning the project treats as an error', async ({ workspace }) => {
        const graph = await workspace.write(written(LOCKED)).graph({ createNodes, createDependencies });
        const { cwd, commands } = await targetOptions(Upgraded, graph, 'Workspace', 'upgrade--dotnet');
        const [tool, ...args] = Array.lastNonEmpty(commands).apply;

        execFileSync(...workspace.spawned(tool, args, { cwd: join(workspace.root, cwd), stdio: 'ignore' }));

        expect(stale(workspace)).toBe(false);
    });
});

describe('check--dotnet-restore', () => {
    it.for([
        { case: 'RestoreLockedMode', stated: LOCKED },
        { case: 'no RestoreLockedMode', stated: '' },
    ])('fails on the stale lock file of a project stating $case and leaves it', async ({ stated }, { workspace }) => {
        const graph = await workspace.write(written(stated)).graph({ createNodes, createDependencies });

        const { success, terminalOutput } = await workspace.run(graph, 'Workspace', 'check--dotnet-restore');

        expect([success, /error NU1004/u.test(terminalOutput), stale(workspace)]).toStrictEqual([false, true, true]);
    });
});
