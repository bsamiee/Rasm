import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-rhino';
import { packYak } from '@rasm/nx-rhino/executors/pack/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const csproj = ({ version, targetExt = '.rhp', extra = '' }: { readonly version?: string; readonly targetExt?: string; readonly extra?: string } = {}) =>
    `<Project Sdk="Microsoft.NET.Sdk">\n  <PropertyGroup>\n    <TargetFramework>net10.0</TargetFramework>\n    <TargetExt>${targetExt}</TargetExt>\n    <IsPublishable>true</IsPublishable>\n${version === undefined ? '' : `    <Version>${version}</Version>\n`}  </PropertyGroup>\n${extra}</Project>\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('pack executor', () => {
    it('stages publish files excluding earlier .yak archives, forwards --platform, and replaces earlier archives in outputPath', async ({ workspace }) => {
        const log = join(workspace.root, 'yak.log');
        workspace.commands({ yak: `printf '%s\\n' "$@" > '${log}'\ncontents=$(find . -type f | sort)\nprintf '%s\\n' "$contents" > arches-0.1.0-rh9_0-mac.yak` });
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
            .write({
                'apps/Arches/Arches.csproj': csproj({ version: '0.1.0', extra: '<ItemGroup><SupportedPlatform Remove="@(SupportedPlatform)" /><SupportedPlatform Include="macOS" /></ItemGroup>' }),
                'out/publish/manifest.yml': "name: Arches\nversion: 0.1.0\nauthors:\n- Suite\ndescription: 'Rhino arches plug-in'\n",
                'out/publish/Arches.rhp': 'plugin binary',
                'out/publish/old-0.0.1-mac.yak': 'ignored stale archive in publish dir',
                'out/package/arches-0.0.9-rh9_0-mac.yak': 'earlier archive',
                'out/package/arches-studio-0.1.0-rh9_0-mac.yak': 'different package',
                'out/package/notes.txt': 'kept sibling',
            })
            .graph(plugin, { outputPath: 'out/package', source: 'out/publish' });

        await expect(workspace.execute(packYak, { graph, project: 'Arches', target: 'pack' })).resolves.toStrictEqual({ success: true });

        expect({
            args: readFileSync(log, 'utf-8').trim().split('\n'),
            staged: readFileSync(join(workspace.root, 'out/package/arches-0.1.0-rh9_0-mac.yak'), 'utf-8').trim().split('\n').toSorted(),
            notes: readFileSync(join(workspace.root, 'out/package/notes.txt'), 'utf-8'),
            remaining: [...workspace.files()].filter((file) => file.startsWith('out/package/')).toSorted(),
        }).toStrictEqual({ args: ['build', '--platform', 'mac'], staged: ['./Arches.rhp', './manifest.yml'], notes: 'kept sibling', remaining: ['out/package/arches-0.1.0-rh9_0-mac.yak', 'out/package/arches-studio-0.1.0-rh9_0-mac.yak', 'out/package/notes.txt'] });
    });

    it('infers publish directory from build dependentTasksOutputFiles when source is omitted', async ({ workspace }) => {
        workspace.commands({ yak: 'contents=$(find . -type f | sort)\nprintf "%s\\n" "$contents" > marker-1.2.3-any-any.yak' });
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
            .write({
                'rhino/Marker.csproj': csproj(),
                'rhino/project.json': Formatter.formatJson({ name: 'Marker', targets: { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/out/publish'] } } }),
                'out/publish/manifest.yml': "name: Marker\nversion: 1.2.3\nauthors:\n- Suite\ndescription: 'Marks points'\n",
                'out/publish/Marker.rhp': 'plugin binary',
            })
            .graph(plugin, { outputPath: 'out/package' });

        await expect(workspace.execute(packYak, { graph, project: 'Marker', target: 'pack' })).resolves.toStrictEqual({ success: true });

        expect(readFileSync(join(workspace.root, 'out/package/marker-1.2.3-any-any.yak'), 'utf-8').trim().split('\n').toSorted()).toStrictEqual(['./Marker.rhp', './manifest.yml']);
    });
});
