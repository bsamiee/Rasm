import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execute as publish } from '@rasm/nx/executors/release-publish';
import { it as workspaced } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const registry = {
    '.artifacts/lib/lib-1.0.0.tgz': 'archive',
    'lib/project.json': JSON.stringify({
        name: 'lib',
        targets: {
            pack: { executor: 'nx:noop', outputs: ['{workspaceRoot}/.artifacts/lib'] },
            'nx-release-publish': { executor: '@rasm/nx:release-publish', dependsOn: ['pack'], inputs: [{ dependentTasksOutputFiles: '**/*.tgz' }] },
        },
    }),
};

const COMMAND = String.raw`printf '%s|%s|%s|%s|%s\n' push {args.file} {args.version} {args.tag} {args.distTag} >> published.txt`;
const PREVIEW_COMMAND = String.raw`printf '%s|%s|%s\n' preview {args.file} {args.distTag} >> published.txt`;

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = workspaced
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('baseGraph', { scope: 'file' }, ({ fileWorkspace }) => fileWorkspace.write(registry).graph({}))
    .extend('released', ({ workspace, baseGraph, onTestFinished }) => (files: Readonly<Record<string, string>>, tags: readonly string[], release?: object) => {
        vi.stubEnv('LIB_SECRET', 'token-value');
        vi.stubEnv('BLANK_TOKEN', '');
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        workspace.write({ '.gitignore': '.artifacts\n*.txt\n', 'nx.json': JSON.stringify({ release: release ?? { projects: ['*'], projectsRelationship: 'independent' } }), ...files }).committed(...tags);
        return { graph: baseGraph, recorded: (file: string) => (existsSync(join(workspace.root, file)) ? readFileSync(join(workspace.root, file), 'utf-8').trim().split('\n') : []) };
    });

describe('release-publish executor', () => {
    it.for([
        { case: 'HEAD holds no project tag', tags: [], options: { credentials: ['LIB_SECRET'] }, published: [] },
        { case: 'credentials are set and HEAD holds a stable tag', tags: ['lib@1.0.0'], options: { credentials: ['LIB_SECRET'] }, published: ['push|.artifacts/lib/lib-1.0.0.tgz|1.0.0|lib@1.0.0|latest'] },
        { case: 'a dry run runs preview without needing a tag or credentials', tags: [], options: { credentials: ['UNSET_TOKEN'], preview: [PREVIEW_COMMAND], dryRun: true }, published: ['preview|.artifacts/lib/lib-1.0.0.tgz|latest'] },
    ])('handles $case', async ({ tags, options, published }, { workspace, released }) => {
        const { graph, recorded } = released(registry, tags);

        await publish({ commands: [COMMAND], ...options }, workspace.context(graph, 'lib', 'nx-release-publish'));

        expect(recorded('published.txt')).toStrictEqual(published);
    });

    it('skips publish and names every unset or empty credential variable', async ({ workspace, released, log }) => {
        const { graph, recorded } = released(registry, ['lib@1.0.0']);

        await publish({ commands: [COMMAND], credentials: ['LIB_SECRET', 'UNSET_TOKEN', 'BLANK_TOKEN'] }, workspace.context(graph, 'lib', 'nx-release-publish'));

        expect(recorded('published.txt')).toStrictEqual([]);
        expect(log).toHaveBeenCalledWith('skipped lib: UNSET_TOKEN, BLANK_TOKEN not set');
    });

    it('shell-quotes substituted {args.file} tokens holding shell metacharacters without executing them', async ({ workspace, released }) => {
        const hostile = '.artifacts/lib/lib-$(touch PWNED).tgz';
        const { graph, recorded } = released({ 'lib/project.json': registry['lib/project.json'], [hostile]: 'archive' }, ['lib@1.0.0']);

        await publish({ commands: [String.raw`printf '%s\n' {args.file} >> published.txt`], credentials: ['LIB_SECRET'] }, workspace.context(graph, 'lib', 'nx-release-publish'));

        expect([recorded('published.txt'), existsSync(join(workspace.root, 'PWNED'))]).toStrictEqual([[hostile], false]);
    });

    it('derives distTag from the first prerelease identifier and cleans up {args.scratch} after running', async ({ workspace, released }) => {
        const { graph, recorded } = released(registry, ['lib@1.0.0-beta.2'], { projects: ['*'], projectsRelationship: 'independent', releaseTag: { strictPreid: false } });

        await publish({ commands: [String.raw`printf '%s|%s\n' {args.distTag} {args.scratch} >> published.txt`], credentials: ['LIB_SECRET'] }, workspace.context(graph, 'lib', 'nx-release-publish'));

        const [line = ''] = recorded('published.txt');
        const [distTag, scratchDir = ''] = line.split('|');

        expect([distTag, scratchDir.length > 0, existsSync(scratchDir)]).toStrictEqual(['beta', true, false]);
    });

    it('skips release files whose version is already reported by VersionActions.readCurrentVersionFromRegistry', async ({ workspace, released, log }) => {
        workspace.install(import.meta.resolve('nx/package.json'));
        const { recorded } = released(
            {
                ...registry,
                'tools/actions.mjs': [
                    "import { VersionActions } from 'nx/release';",
                    'export default class FakeActions extends VersionActions {',
                    '    validManifestFilenames = ["project.json"];',
                    '    async readCurrentVersionFromSourceManifest() { return { currentVersion: "1.0.0", manifestPath: "lib/project.json" }; }',
                    '    async readCurrentVersionFromRegistry() { return { currentVersion: "1.0.0", logText: "already on fake registry" }; }',
                    '    async readCurrentVersionOfDependency() { return { currentVersion: null, dependencyCollection: null }; }',
                    '    async updateProjectVersion() { return []; }',
                    '    async updateProjectDependencies() { return []; }',
                    '}',
                ].join('\n'),
                'lib/project.json': JSON.stringify({
                    name: 'lib',
                    release: { version: { versionActions: './tools/actions.mjs' } },
                    targets: {
                        pack: { executor: 'nx:noop', outputs: ['{workspaceRoot}/.artifacts/lib'] },
                        'nx-release-publish': { executor: '@rasm/nx:release-publish', dependsOn: ['pack'], inputs: [{ dependentTasksOutputFiles: '**/*.tgz' }] },
                    },
                }),
            },
            ['lib@1.0.0'],
        );
        const graph = await workspace.graph({});

        await publish({ commands: [COMMAND], credentials: ['LIB_SECRET'] }, workspace.context(graph, 'lib', 'nx-release-publish'));

        expect(recorded('published.txt')).toStrictEqual([]);
        expect(log).toHaveBeenCalledWith(expect.stringContaining('already holds 1.0.0'));
    });
});
