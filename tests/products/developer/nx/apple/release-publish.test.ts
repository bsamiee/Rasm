import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execute } from '@rasm/nx-apple/executors/release-publish';
import { outputs, pathed, it as workspaced } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

vi.mock(import('@nx/devkit/internal'), async (actual) => ({ ...(await actual()), workspaceDataDirectory: 'tmp/project-graph-cache' }));

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATTERN = '{projectName}-v{version}';
const TAGS = ['Other-v1.0.0', 'Relay-v1.0.0'];
const relay = {
    '.gitignore': 'build\n',
    'nx.json': JSON.stringify({ release: { groups: { apps: { projects: ['Relay'], projectsRelationship: 'independent', releaseTag: { pattern: PATTERN } } } } }),
    'Relay/project.json': JSON.stringify({
        name: 'Relay',
        targets: {
            'pack--ditto': { executor: 'nx:noop', outputs: ['{projectRoot}/build/Relay/*.dmg', '{projectRoot}/build/Relay/*.zip', '{projectRoot}/build/Relay/Relay.xcarchive'] },
            'nx-release-publish': { executor: '@rasm/nx-apple:release-publish', dependsOn: ['pack--ditto'], inputs: [{ dependentTasksOutputFiles: '**/*' }] },
        },
    }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced
    .extend('log', { auto: true }, ({}, { onCleanup }) => {
        const log = vi.spyOn(console, 'log').mockReturnValue(undefined);
        onCleanup(() => log.mockRestore());
        return log;
    })
    .extend('tagged', ({ workspace }) => (files: Readonly<Record<string, string>>, tags: readonly string[]) => {
        const git = (...args: readonly string[]) => execFileSync(...workspace.spawned('git', ['-c', 'user.name=Suite', '-c', 'user.email=suite@example.com', '-c', 'commit.gpgsign=false', '-c', 'tag.gpgsign=false', ...args]));
        workspace.write(files);
        git('init', '--quiet', '--initial-branch=main');
        git('add', '.');
        git('commit', '--quiet', '--message', 'base');
        tags.forEach((tag) => {
            git('tag', '--annotate', tag, '--message', tag);
        });
        return workspace.graph({});
    });

describe('release-publish', () => {
    it('previews the feed under the tag the release group pattern makes for the project at HEAD', async ({ workspace, tagged, log, onTestFinished }) => {
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        vi.stubEnv('SPARKLE_ED_PRIVATE_KEY', 'key');
        vi.stubEnv('SPARKLE_FEED_BUCKET', 'feeds');
        const graph = await tagged({ ...relay, 'Relay/build/Relay/Relay.dmg': 'image' }, TAGS);

        await execute({ exports: [{ archive: 'Relay/build/Relay/Relay.xcarchive' }], dryRun: true }, workspace.context(graph, 'Relay', 'nx-release-publish'));

        expect(log).toHaveBeenCalledWith('Would publish the Sparkle feed of Relay.dmg for Relay-v1.0.0 through generate_appcast and cf r2 objects put');
    });

    it('signs the feed under the release asset prefix and uploads it to the SUFeedURL path through the bin the cf package declares', async ({ workspace, tagged }) => {
        const archive = 'Relay/build/Relay/Relay.xcarchive';
        const graph = await tagged(
            {
                ...relay,
                'Relay/build/Relay/Relay.dmg': 'image',
                [`${archive}/Info.plist`]: JSON.stringify({ ApplicationProperties: { ApplicationPath: 'Applications/Relay.app' } }),
                [`${archive}/Products/Applications/Relay.app/Contents/Info.plist`]: JSON.stringify({ SUFeedURL: 'https://updates.example.com/apple/relay/appcast.xml' }),
            },
            TAGS,
        );
        pathed(join(workspace.root, '.bin'), {
            git: 'exec /usr/bin/git "$@"',
            plutil: 'exec /usr/bin/plutil "$@"',
            gh: `printf '%s\\n' '${JSON.stringify({ assets: [{ name: 'Relay.dmg', url: 'https://github.com/example/relay/releases/download/Relay-v1.0.0/Relay.dmg' }] })}'`,
            generate_appcast: String.raw`printf '%s\n' "$4" > appcast-prefix
/bin/cat > appcast-key
printf '%s\n' '<rss />' > "$6"`,
            node: String.raw`printf '%s\n' "$@" > r2-args
/bin/cat "$9" > r2-body`,
        });
        vi.stubEnv('SPARKLE_ED_PRIVATE_KEY', 'fixture-key');
        vi.stubEnv('SPARKLE_FEED_BUCKET', 'feeds');

        const { success } = await execute({ exports: [{ archive }] }, workspace.context(graph, 'Relay', 'nx-release-publish'));

        const read = (file: string) => readFileSync(join(workspace.root, file), 'utf-8').trim();
        expect({ success, key: read('appcast-key'), prefix: read('appcast-prefix'), body: read('r2-body'), args: read('r2-args').split('\n') }).toStrictEqual({
            success: true,
            key: 'fixture-key',
            prefix: 'https://github.com/example/relay/releases/download/Relay-v1.0.0/',
            body: '<rss />',
            args: [expect.stringMatching(/\/node_modules\/cf\/bin\/cf$/u), 'r2', 'objects', 'put', 'apple/relay/appcast.xml', '--bucket-name', 'feeds', '--file', expect.stringMatching(/\/appcast\.xml$/u), '--content-type', 'application/xml'],
        });
    });

    it('skips the feed of an archive with a zip and no disk image beside it, as pack--ditto writes without notary credentials', async ({ workspace, tagged, log, onTestFinished }) => {
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        vi.stubEnv('SPARKLE_ED_PRIVATE_KEY', 'key');
        vi.stubEnv('SPARKLE_FEED_BUCKET', 'feeds');
        const graph = await tagged({ ...relay, 'Relay/build/Relay/Relay.zip': 'archive' }, TAGS);

        const { success } = await execute({ exports: [{ archive: 'Relay/build/Relay/Relay.xcarchive' }] }, workspace.context(graph, 'Relay', 'nx-release-publish'));

        expect({ success, logged: log.mock.calls.map((call) => String(call.at(-1))) }).toStrictEqual({ success: true, logged: [expect.stringMatching(/^Skipped the Sparkle feed of Relay\/build\/Relay\/Relay\.xcarchive: no disk image sits beside it/u)] });
    });

    it('refuses where pack--ditto wrote nothing, naming its declared outputs', async ({ workspace, tagged }) => {
        const graph = await tagged(relay, TAGS);

        const published = execute({ exports: [{ archive: 'Relay/build/Relay/Relay.xcarchive' }] }, workspace.context(graph, 'Relay', 'nx-release-publish'));

        await expect(published).rejects.toThrow(`Relay:nx-release-publish unmatched input: **/*, outputs: ${outputs(graph, 'Relay', 'pack--ditto').join(' ')}, tasks: Relay:pack--ditto`);
    });
});
