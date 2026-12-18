import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import plugin from '@rasm/nx-rhino';
import { packYak } from '@rasm/nx-rhino/executors/pack/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';
import { rhinoPlugIn } from '#/rhino-plug-in';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const MANIFEST = "name: Arches\nversion: 0.1.0\nauthors:\n- Suite\ndescription: 'Rhino arches plug-in'\n";

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('pack executor', () => {
    it('builds the archive from the publish folder without its old archives, and replaces only the earlier archives of the same package', async ({ workspace }) => {
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
            .commands({ yak: `printf '%s\n' "$@" > '${workspace.root}/yak.log'\nfind . -type f | sort > ../listing\nmv ../listing arches-0.1.0-rh9_0-mac.yak` })
            .write({
                'apps/Arches/Arches.csproj': rhinoPlugIn({ Version: '0.1.0' }, '  <ItemGroup>\n    <SupportedPlatform Remove="@(SupportedPlatform)" />\n    <SupportedPlatform Include="macOS" />\n  </ItemGroup>\n'),
                'out/publish/manifest.yml': MANIFEST,
                'out/publish/Arches.rhp': 'plug-in',
                'out/publish/old-0.0.1-mac.yak': 'archive left in the publish folder',
                'out/package/arches-0.0.9-rh9_0-mac.yak': 'earlier archive',
                'out/package/ARCHES-0.0.8-rh8_0-mac.yak': 'earlier archive, upper case',
                'out/package/arches-studio-0.1.0-rh9_0-mac.yak': 'another package',
                'out/package/notes.txt': 'kept',
            })
            .graph(plugin, { outputPath: 'out/package', source: 'out/publish' });

        const { success } = await workspace.execute(packYak, { graph, project: 'Arches', target: 'pack' });

        expect(success).toBe(true);
        expect(['yak.log', 'out/package/arches-0.1.0-rh9_0-mac.yak'].map((file) => readFileSync(join(workspace.root, file), 'utf-8'))).toStrictEqual(['build\n--platform\nmac\n', './Arches.rhp\n./manifest.yml\n']);
        expect([...workspace.files()].filter((file) => file.startsWith('out/package/')).toSorted()).toStrictEqual(['out/package/arches-0.1.0-rh9_0-mac.yak', 'out/package/arches-studio-0.1.0-rh9_0-mac.yak', 'out/package/notes.txt']);
    });

    it('finds the publish folder by the manifest the build outputs, where no source is set', async ({ workspace }) => {
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
            .commands({ yak: 'find . -type f | sort > ../listing\nmv ../listing marker-1.2.3-any-any.yak' })
            .write({ 'rhino/Marker.csproj': rhinoPlugIn(), 'rhino/project.json': Formatter.formatJson({ name: 'Marker', targets: { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/out/publish'] } } }), 'out/publish/manifest.yml': MANIFEST.replace('Arches', 'Marker'), 'out/publish/Marker.rhp': 'plug-in' })
            .graph(plugin, { outputPath: 'out/package' });

        await workspace.execute(packYak, { graph, project: 'Marker', target: 'pack' });

        expect(readFileSync(join(workspace.root, 'out/package/marker-1.2.3-any-any.yak'), 'utf-8')).toBe('./Marker.rhp\n./manifest.yml\n');
    });

    it.for([
        { case: 'a publish folder without manifest.yml', publish: { 'out/publish/Arches.rhp': 'plug-in' }, yak: 'touch arches-0.1.0-rh9_0-any.yak', refusal: /manifest\.yml missing in publish output/v },
        { case: 'a yak build that writes two archives', publish: { 'out/publish/manifest.yml': MANIFEST }, yak: 'touch arches-0.1.0-rh9_0-any.yak arches-0.1.0-rh9_0-mac.yak', refusal: /must write one \.yak archive/v },
        { case: 'an archive whose name states no version', publish: { 'out/publish/manifest.yml': MANIFEST }, yak: 'touch arches.yak', refusal: /Invalid Yak archive filename: arches\.yak/v },
    ])('refuses $case and leaves the output folder as it was', async ({ publish, yak, refusal }, { workspace }) => {
        const graph = await workspace
            .commands({ yak })
            .write({ 'Arches/Arches.csproj': rhinoPlugIn(), 'out/package/arches-0.0.9-rh9_0-any.yak': 'earlier archive', ...publish })
            .graph(plugin, { outputPath: 'out/package', source: 'out/publish' });

        await expect(workspace.execute(packYak, { graph, project: 'Arches', target: 'pack' })).rejects.toSatisfy(matchError(refusal));
        expect([...workspace.files()].filter((file) => file.startsWith('out/package/'))).toStrictEqual(['out/package/arches-0.0.9-rh9_0-any.yak']);
    });
});
