import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { Formatter, Number, Record, String, Struct } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/msbuild-analyzer';

// --- [FIXTURES] ------------------------------------------------------------------------

const CATALOG = 'App/Directory.Packages.props';
const ROLLBACK = 'App/workloads.json';

const PINS: Record.ReadonlyRecord<string, { readonly requirement: string; readonly currentVersion: string; readonly listed: readonly string[]; readonly expectedVersion: string }> = {
    'Net1.0.0': { requirement: 'moves an exact version to the newest release, in a row whose id holds that version', currentVersion: '1.0.0', listed: ['1.0.0', '1.9.0', '1.10.0'], expectedVersion: '1.10.0' },
    Bounded: { requirement: 'keeps a range below its excluded bound, prereleases of that bound included', currentVersion: '[1.0.0, 2.0.0)', listed: ['1.0.0', '1.5.0', '2.0.0-beta.1', '2.0.0'], expectedVersion: '[1.5.0, 2.0.0)' },
    Commits: { requirement: 'takes no prerelease a commit names', currentVersion: '1.0.0', listed: ['1.0.0', '1.1.0-gabcdef1', '1.1.0-alpha.1.abcdef12'], expectedVersion: '1.0.0' },
    Dropped: { requirement: 'moves a version no feed holds to the newest one listed', currentVersion: '3.0.0', listed: ['1.0.0', '2.0.0'], expectedVersion: '2.0.0' },
    Shared: { requirement: 'satisfies the local dependent and both packages on the shared SDK pin', currentVersion: '1.0.0', listed: ['1.0.0', '1.1.0', '1.2.0', '1.3.0', '2.0.0'], expectedVersion: '1.1.0' },
    Dependent: { requirement: 'leaves a package at its newest release', currentVersion: '1.0.0', listed: ['1.0.0'], expectedVersion: '1.0.0' },
};

const DEPENDENCIES: Record.ReadonlyRecord<string, string> = {
    'Dependent.1.0.0': '<group targetFramework="net10.0"><dependency id="Shared" version="[1.0.0, 2.0.0)" /></group>',
    'Shared.1.2.0': '<dependency id="Runtime" version="1.1.0" /><dependency id="Runtime.Core" version="1.0.0" />',
    'Shared.1.3.0': '<dependency id="Runtime" version="1.0.0" /><dependency id="Runtime.Core" version="1.1.0" />',
    'Runtime.Core.1.0.0': '<dependency id="Host" version="[1.0.0, 1.3.0)" />',
};
const RUNTIME = ['Runtime', 'Runtime.Core'];
const LISTED = { ...Record.map(PINS, Struct.get('listed')), ...Struct.Record(RUNTIME, ['1.0.0', '1.1.0']), Host: ['1.0.0', '1.2.0', '1.3.0', '2.0.0'], 'fixture.workload.Manifest-11.0.100': ['1.0.0', '1.4.0'] };
const SDK = '<Project><PropertyGroup><BundledRuntimeVersion>1.0.0</BundledRuntimeVersion></PropertyGroup></Project>';

const catalog = (version: 'currentVersion' | 'expectedVersion', line: string) => {
    const rows = Record.collect(PINS, (id, pin) => `<PackageVersion Include="${id}" Version="${pin[version]}" />`);
    const column = Number.ReducerMax.combineAll(rows.map(String.length)) + 1;
    return `\uFEFF<Project>\r\n  <PropertyGroup>\r\n    <HostLine>${line}</HostLine>\r\n    <HostMinimum>$(HostLine.TrimStart(\`[\`).Split(\`,\`)[0])</HostMinimum>\r\n  </PropertyGroup>\r\n  <ItemGroup>\r\n${rows.map((row, index) => `    ${row.padEnd(column)}<!-- Row ${index} -->\r\n`).join('')}    <PackageVersion Include="Host" Version="$(HostMinimum)" />\r\n  </ItemGroup>\r\n</Project>\r\n`;
};

const initialCatalog = catalog('currentVersion', '[1.0.0, 2.0)');

const it = test.extend('upgrade', { scope: 'file' }, async ({ fileWorkspace, msbuildAnalyzer }) => {
    const locked = Record.map({ ...Record.map(PINS, Struct.get('currentVersion')), ...Struct.Record([...RUNTIME, 'Host'], '1.0.0') }, (requested) => ({ type: 'Direct', requested, resolved: '1.0.0', contentHash: '' }));
    fileWorkspace.write({
        'Sdk.props': SDK,
        'App/Workspace.slnx': '<Solution><Project Path="App.csproj" /></Solution>',
        'App/Directory.Build.props': `<Project><Import Project="../Sdk.props" /><PropertyGroup><ManagePackageVersionsCentrally>true</ManagePackageVersionsCentrally><RuntimeVersion>$(BundledRuntimeVersion)</RuntimeVersion></PropertyGroup><ItemGroup><PackageVersion Include="${RUNTIME.join(';')}" Version="$(RuntimeVersion)" /></ItemGroup></Project>`,
        'NuGet.config': '<configuration><packageSources><clear /><add key="feed" value="feed" /></packageSources></configuration>',
        'App/App.csproj': `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup><ItemGroup><PackageReference Include="${Record.keys(locked).join(';')}" /></ItemGroup></Project>`,
        'App/packages.lock.json': Formatter.formatJson({ version: 2, dependencies: { 'net10.0': locked } }),
        [CATALOG]: initialCatalog,
        [ROLLBACK]: Formatter.formatJson({ 'fixture.workload': '1.0.0/11.0.100' }),
    });
    await Promise.all(
        Record.toEntries(LISTED).flatMap(([id, versions]) =>
            versions.map((version) =>
                fileWorkspace.zip(`feed/${id}.${version}.nupkg`, {
                    [`${id}.nuspec`]: `<?xml version="1.0" encoding="utf-8"?><package xmlns="http://schemas.microsoft.com/packaging/2013/05/nuspec.xsd"><metadata><id>${id}</id><version>${version}</version><authors>Suite</authors><description>${id}</description><dependencies>${DEPENDENCIES[`${id}.${version}`] ?? ''}</dependencies></metadata></package>`,
                }),
            ),
        ),
    );
    const read = (file: string) => readFileSync(join(fileWorkspace.root, file), 'utf-8');
    const run = async (...options: readonly string[]) => {
        const { stdout } = await fileWorkspace.run('dotnet', [msbuildAnalyzer, 'upgrade', 'App/Workspace.slnx', '--workloads', ROLLBACK, ...options]);
        return { printed: stdout, catalog: read(CATALOG), rollback: read(ROLLBACK), sdk: read('Sdk.props') };
    };
    return { preview: await run('--dry-run'), applied: await run() };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('catalog upgrade', () => {
    it.for(Record.collect(PINS, (id, { requirement, expectedVersion }) => ({ id, requirement, expectedVersion })))('$requirement', ({ id, expectedVersion }, { upgrade }) => {
        expect(upgrade.applied.catalog).toContain(`<PackageVersion Include="${id}" Version="${expectedVersion}" />`);
    });

    it('moves the computed host minimum within the SDK dependency range, realigns comments, and keeps every other byte', ({ upgrade }) => {
        expect(upgrade.applied.catalog).toBe(catalog('expectedVersion', '[1.2.0, 2.0)'));
    });

    it('moves a workload manifest within its feature band', ({ upgrade }) => {
        expect(upgrade.applied.rollback).toBe(Formatter.formatJson({ 'fixture.workload': '1.4.0/11.0.100' }));
    });

    it('leaves the imported SDK untouched when a local version reads its runtime pin', ({ upgrade }) => {
        expect(upgrade.applied.sdk).toBe(SDK);
    });

    it('previews the moves it applies and writes none of them', ({ upgrade: { preview, applied } }) => {
        expect(preview).toStrictEqual({ printed: applied.printed, catalog: initialCatalog, rollback: Formatter.formatJson({ 'fixture.workload': '1.0.0/11.0.100' }), sdk: SDK });
    });
});
