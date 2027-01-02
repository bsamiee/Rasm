import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { ZipFile } from 'node:zlib';
import plugin from '@rasm/nx-rhino';
import { packExecutor } from '@rasm/nx-rhino/executors/pack/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';
import { rhinoPlugIn } from '#/rhino-plug-in';

// --- [OPERATIONS] ----------------------------------------------------------------------

const archived = async (file: string) => {
    await using zip = await ZipFile.open(file);
    return await Promise.all(
        [...zip.keys()].map(async (name) => {
            const entry = await zip.get(name);
            return [name, new TextDecoder().decode(await entry.content())];
        }),
    );
};

// --- [FIXTURES] ------------------------------------------------------------------------

const manifest = (name: string, version: string) => `name: ${name}\nversion: ${version}\nauthors:\n- Suite\ndescription: '${name} plug-in'\nkeywords:\n- guid:a0000000-0000-4000-8000-000000000001\n`;
const arches = manifest('Arches', '0.1.0');

const it = Workspace.it.extend('pack', ({ workspace }) => {
    const graph = { nodes: { Arches: { name: 'Arches', type: 'app', data: { root: '.' } } }, dependencies: {} } as const;
    return (platform = 'any') => packExecutor({ source: 'out/publish', outputPath: 'out/package', platform }, workspace.context({ graph, project: 'Arches', target: 'pack' }));
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('pack executor', () => {
    it('packs only the files listed for each system and replaces both archives together, leaving other packages alone', async ({ workspace, pack }) => {
        await workspace.zip('mac.zip', { 'manifest.yml': arches, 'Arches.rhp': 'plug-in', 'lib/shaders.metallib': 'shaders' });
        await workspace.zip('win.zip', { 'manifest.yml': arches, 'Arches.rhp': 'plug-in', 'lib/windows.dll': 'native' });
        workspace
            .commands({ yak: `{ printf '%s\n' "$@"; find . -type f | LC_ALL=C sort; } >> '${workspace.root}/yak.log'\ncp "${workspace.root}/$3.zip" "arches-0.1.0-rh9_0-$3.yak"` })
            .write({
                'out/publish/manifest.yml': arches,
                'out/publish/Arches.rhp': 'plug-in',
                'out/publish/yak-files.json': Formatter.formatJson({ mac: ['Arches.rhp', 'lib/shaders.metallib', 'manifest.yml'], win: ['Arches.rhp', 'lib/windows.dll', 'manifest.yml'] }),
                'out/publish/lib/shaders.metallib': 'shaders',
                'out/publish/lib/windows.dll': 'native',
                'out/publish/unlisted.dll': 'obsolete',
                'out/package/arches-0.1.0-rh9_0-win.yak': 'earlier Windows archive',
                'out/publish/old-0.0.1-mac.yak': 'archive left in the publish folder',
                'out/package/arches-0.0.9-rh9_0-mac.yak': 'earlier archive',
                'out/package/ARCHES-0.0.8-rh8_0-mac.yak': 'earlier archive, upper case',
                'out/package/arches-studio-0.1.0-rh9_0-mac.yak': 'another package',
                'out/package/notes.txt': 'kept',
            });

        const { success } = await pack();

        expect(success).toBe(true);
        expect(readFileSync(join(workspace.root, 'yak.log'), 'utf-8')).toBe('build\n--platform\nmac\n./Arches.rhp\n./lib/shaders.metallib\n./manifest.yml\nbuild\n--platform\nwin\n./Arches.rhp\n./lib/windows.dll\n./manifest.yml\n');
        await expect(archived(join(workspace.root, 'out/package/arches-0.1.0-rh9_0-mac.yak'))).resolves.toStrictEqual([
            ['Arches.rhp', 'plug-in'],
            ['lib/shaders.metallib', 'shaders'],
            ['manifest.yml', arches],
        ]);
        await expect(archived(join(workspace.root, 'out/package/arches-0.1.0-rh9_0-win.yak'))).resolves.toStrictEqual([
            ['Arches.rhp', 'plug-in'],
            ['lib/windows.dll', 'native'],
            ['manifest.yml', arches],
        ]);
        expect([...workspace.files()].filter((file) => file.startsWith('out/package/')).toSorted()).toStrictEqual(['out/package/arches-0.1.0-rh9_0-mac.yak', 'out/package/arches-0.1.0-rh9_0-win.yak', 'out/package/arches-studio-0.1.0-rh9_0-mac.yak', 'out/package/notes.txt']);
    });

    it('keeps obsolete assemblies out of a universal package even when the host has its own platform', async ({ workspace, pack }) => {
        await workspace.zip('any.zip', { 'manifest.yml': arches, 'Arches.rhp': 'plug-in' });
        workspace
            .commands({ yak: `find . -type f | LC_ALL=C sort > '${workspace.root}/yak.log'\ncp "${workspace.root}/$3.zip" "arches-0.1.0-rh9_0-$3.yak"` })
            .write({ 'out/publish/manifest.yml': arches, 'out/publish/Arches.rhp': 'plug-in', 'out/publish/yak-files.json': Formatter.formatJson({ any: ['Arches.rhp', 'manifest.yml'] }), 'out/publish/old.dll': 'obsolete' });

        const { success } = await pack('mac');

        expect(success).toBe(true);
        expect(readFileSync(join(workspace.root, 'yak.log'), 'utf-8')).toBe('./Arches.rhp\n./manifest.yml\n');
    });

    it('finds the publish folder by the manifest the build outputs, where no source is set', async ({ workspace }) => {
        await workspace.zip('built.zip', { 'manifest.yml': manifest('Marker', '1.2.3') });
        const graph = await workspace
            .install(import.meta.resolve('@rasm/nx-rhino/package.json'))
            .commands({ yak: `find . -type f | LC_ALL=C sort > '${workspace.root}/yak.log'\ncp '${workspace.root}/built.zip' marker-1.2.3-any-any.yak` })
            .write({
                'rhino/Marker.csproj': rhinoPlugIn(),
                'rhino/project.json': Formatter.formatJson({ name: 'Marker', targets: { build: { executor: 'nx:noop', outputs: ['{workspaceRoot}/out/publish'] } } }),
                'out/publish/manifest.yml': manifest('Marker', '1.2.3'),
                'out/publish/Marker.rhp': 'plug-in',
                'out/publish/old-0.0.1-mac.yak': 'old archive',
            })
            .graph(plugin, { outputPath: 'out/package' });

        await workspace.execute(packExecutor, { graph, project: 'Marker', target: 'pack' });

        expect(readFileSync(join(workspace.root, 'yak.log'), 'utf-8')).toBe('./Marker.rhp\n./manifest.yml\n');
        await expect(archived(join(workspace.root, 'out/package/marker-1.2.3-any-any.yak'))).resolves.toStrictEqual([['manifest.yml', manifest('Marker', '1.2.3')]]);
    });

    it.for([
        { case: 'a publish folder without manifest.yml', publish: { 'out/publish/Arches.rhp': 'plug-in' }, yak: 'touch arches-0.1.0-rh9_0-any.yak', refusal: /missing \(out\/publish\/manifest\.yml\)/v },
        { case: 'a yak build that writes two archives', publish: { 'out/publish/manifest.yml': arches }, yak: 'touch arches-0.1.0-rh9_0-any.yak arches-0.1.0-rh9_0-mac.yak', refusal: /Arches: ambiguous \(arches-0\.1\.0-rh9_0-any\.yak, arches-0\.1\.0-rh9_0-mac\.yak\)/v },
        { case: 'an archive whose name states no version', publish: { 'out/publish/manifest.yml': arches }, yak: 'touch arches.yak', refusal: /Invalid Yak archive filename: arches\.yak/v },
    ])('refuses $case and preserves the previous archive bytes', async ({ publish, yak, refusal }, { workspace, pack }) => {
        const prior = 'out/package/arches-0.0.9-rh9_0-any.yak';
        workspace.commands({ yak }).write({ [prior]: 'earlier archive', ...publish });

        await expect(pack()).rejects.toSatisfy(matchError(refusal));
        expect([...workspace.files()].filter((file) => file.startsWith('out/package/'))).toStrictEqual([prior]);
        expect(readFileSync(join(workspace.root, prior), 'utf-8')).toBe('earlier archive');
    });
});
