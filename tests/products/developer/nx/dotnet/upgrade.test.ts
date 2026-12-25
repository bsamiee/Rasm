import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Number, Record, String, Struct } from 'effect';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const CATALOG = 'Directory.Packages.props';
const ROLLBACK = 'workloads.json';
const ANALYZER = join(fileURLToPath(import.meta.resolve('@rasm/nx-dotnet/package.json')), '../msbuild/dist/MsbuildAnalyzer.dll');

const PINS: Record.ReadonlyRecord<string, { readonly requirement: string; readonly currentVersion: string; readonly listed: readonly string[]; readonly expectedVersion: string }> = {
    'Net1.0.0': { requirement: 'moves an exact version to the newest release, in a row whose id holds that version', currentVersion: '1.0.0', listed: ['1.0.0', '1.9.0', '1.10.0'], expectedVersion: '1.10.0' },
    Bounded: { requirement: 'keeps a range below its excluded bound, prereleases of that bound included', currentVersion: '[1.0.0, 2.0.0)', listed: ['1.0.0', '1.5.0', '2.0.0-beta.1', '2.0.0'], expectedVersion: '[1.5.0, 2.0.0)' },
    Commits: { requirement: 'takes no prerelease a commit names', currentVersion: '1.0.0', listed: ['1.0.0', '1.1.0-gabcdef1', '1.1.0-alpha.1.abcdef12'], expectedVersion: '1.0.0' },
    Dropped: { requirement: 'moves a version no feed holds to the newest one listed', currentVersion: '3.0.0', listed: ['1.0.0', '2.0.0'], expectedVersion: '2.0.0' },
    Shared: { requirement: 'holds a package to the range another pinned package depends on', currentVersion: '1.0.0', listed: ['1.0.0', '1.1.0', '2.0.0'], expectedVersion: '1.1.0' },
    Dependent: { requirement: 'leaves a package at its newest release', currentVersion: '1.0.0', listed: ['1.0.0'], expectedVersion: '1.0.0' },
};
const DEPENDENCIES: Record.ReadonlyRecord<string, string> = { Dependent: '<group targetFramework="net10.0"><dependency id="Shared" version="[1.0.0, 2.0.0)" /></group>' };
const LISTED = { ...Record.map(PINS, Struct.get('listed')), Host: ['1.0.0', '1.2.0', '2.0.0'], 'fixture.workload.Manifest-11.0.100': ['1.0.0', '1.4.0'] };

const catalog = (version: 'currentVersion' | 'expectedVersion', line: string) => {
    const rows = Record.collect(PINS, (id, pin) => `<PackageVersion Include="${id}" Version="${pin[version]}" />`);
    const column = Number.ReducerMax.combineAll(rows.map(String.length)) + 1;
    return `\uFEFF<Project>\r\n  <PropertyGroup>\r\n    <HostLine>${line}</HostLine>\r\n    <HostMinimum>$(HostLine.TrimStart(\`[\`).Split(\`,\`)[0])</HostMinimum>\r\n  </PropertyGroup>\r\n  <ItemGroup>\r\n${rows.map((row, index) => `    ${row.padEnd(column)}<!-- Row ${index} -->\r\n`).join('')}    <PackageVersion Include="Host" Version="$(HostMinimum)" />\r\n  </ItemGroup>\r\n</Project>\r\n`;
};
const initialCatalog = catalog('currentVersion', '[1.0.0, 2.0)');

const it = Workspace.it.extend('upgrade', { scope: 'file' }, async ({ fileWorkspace }) => {
    const locked = Record.map(PINS, ({ currentVersion }) => ({ type: 'Direct', requested: currentVersion, resolved: '1.0.0', contentHash: '' }));
    fileWorkspace.write({
        'Workspace.slnx': '<Solution><Project Path="App/App.csproj" /></Solution>',
        'Directory.Build.props': '<Project><PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally></PropertyGroup></Project>',
        'NuGet.config': '<configuration><packageSources><clear /><add key="feed" value="feed" /></packageSources></configuration>',
        'App/App.csproj': `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup><ItemGroup>${Record.keys(PINS)
            .map((id) => `<PackageReference Include="${id}" />`)
            .join('')}</ItemGroup></Project>`,
        'App/packages.lock.json': Formatter.formatJson({ version: 2, dependencies: { 'net10.0': locked } }),
        [CATALOG]: initialCatalog,
        [ROLLBACK]: Formatter.formatJson({ 'fixture.workload': '1.0.0/11.0.100' }),
    });
    await Promise.all(
        Record.toEntries(LISTED).flatMap(([id, versions]) =>
            versions.map((version) =>
                fileWorkspace.zip(`feed/${id}.${version}.nupkg`, {
                    [`${id}.nuspec`]: `<?xml version="1.0" encoding="utf-8"?><package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd"><metadata><id>${id}</id><version>${version}</version><authors>Suite</authors><description>${id}</description><dependencies>${DEPENDENCIES[id] ?? ''}</dependencies></metadata></package>`,
                }),
            ),
        ),
    );
    const read = (file: string) => readFileSync(join(fileWorkspace.root, file), 'utf-8');
    const run = (...options: readonly string[]) => ({ printed: execFileSync(...fileWorkspace.spawned('dotnet', [ANALYZER, 'upgrade', 'Workspace.slnx', '--workloads', ROLLBACK, ...options], { encoding: 'utf-8' })), catalog: read(CATALOG), rollback: read(ROLLBACK) });
    return { preview: run('--dry-run'), applied: run() };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('catalog upgrade', () => {
    it.for(Record.collect(PINS, (id, { requirement, expectedVersion }) => ({ id, requirement, expectedVersion })))('$requirement', ({ id, expectedVersion }, { upgrade }) => {
        expect(new RegExp(`Include="${id}" Version="(?<version>[^"]+)"`, 'v').exec(upgrade.applied.catalog)?.groups?.['version']).toBe(expectedVersion);
    });

    it('moves the range a computed version reads, realigns comments, and keeps every other byte of the file', ({ upgrade }) => {
        expect(upgrade.applied.catalog).toBe(catalog('expectedVersion', '[1.2.0, 2.0)'));
    });

    it('moves a workload manifest within its feature band', ({ upgrade }) => {
        expect(upgrade.applied.rollback).toBe(Formatter.formatJson({ 'fixture.workload': '1.4.0/11.0.100' }));
    });

    it('previews the moves it applies and writes none of them', ({ upgrade: { preview, applied } }) => {
        expect(preview).toStrictEqual({ printed: applied.printed, catalog: initialCatalog, rollback: Formatter.formatJson({ 'fixture.workload': '1.0.0/11.0.100' }) });
    });
});
