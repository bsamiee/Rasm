import assert from 'node:assert/strict';
import { once } from 'node:events';
import { existsSync, readFileSync } from 'node:fs';
import { createServer, type IncomingMessage } from 'node:http';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { releasePublish } from '@rasm/nx/executors/release-publish/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const registry = {
    '.artifacts/lib/lib-1.0.0.tgz': 'archive',
    'lib/project.json': Formatter.formatJson({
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

const test = Workspace.it
    .extend('log', { auto: true }, ({}) => vi.spyOn(console, 'log').mockReturnValue(undefined))
    .extend('baseGraph', { scope: 'file' }, ({ fileWorkspace }) => fileWorkspace.write(registry).graph({}))
    .extend('released', ({ workspace, baseGraph }) => (files: Readonly<Record<string, string>>, tags: readonly string[], release?: object) => {
        vi.stubEnv('LIB_SECRET', 'token-value');
        vi.stubEnv('BLANK_TOKEN', '');
        workspace.write({ '.gitignore': '.artifacts\n*.txt\n', 'nx.json': Formatter.formatJson({ release: release ?? { projects: ['*'], projectsRelationship: 'independent' } }), ...files }).committed(...tags);
        return { graph: baseGraph, recorded: (file: string) => (existsSync(join(workspace.root, file)) ? readFileSync(join(workspace.root, file), 'utf-8').trim().split('\n') : []) };
    });

describe('release-publish executor', () => {
    test.for([
        { case: 'HEAD holds no project tag', tags: [], options: { credentials: ['LIB_SECRET'] }, published: [] },
        { case: 'credentials are set and HEAD holds a stable tag', tags: ['lib@1.0.0'], options: { credentials: ['LIB_SECRET'] }, published: ['push|.artifacts/lib/lib-1.0.0.tgz|1.0.0|lib@1.0.0|latest'] },
        { case: 'dry run runs preview without needing a tag or credentials', tags: [], options: { credentials: ['UNSET_TOKEN'], preview: [PREVIEW_COMMAND], dryRun: true }, published: ['preview|.artifacts/lib/lib-1.0.0.tgz|latest'] },
    ])('handles $case', async ({ tags, options, published }, { workspace, released }) => {
        const { graph, recorded } = released(registry, tags);

        await releasePublish({ commands: [COMMAND], ...options }, workspace.context({ graph, project: 'lib', target: 'nx-release-publish' }));

        expect(recorded('published.txt')).toStrictEqual(published);
    });

    test('skips publish and names every unset or empty credential variable', async ({ workspace, released, log }) => {
        const { graph, recorded } = released(registry, ['lib@1.0.0']);

        await releasePublish({ commands: [COMMAND], credentials: ['LIB_SECRET', 'UNSET_TOKEN', 'BLANK_TOKEN'] }, workspace.context({ graph, project: 'lib', target: 'nx-release-publish' }));

        expect(recorded('published.txt')).toStrictEqual([]);
        expect(log).toHaveBeenCalledWith('skipped lib: UNSET_TOKEN, BLANK_TOKEN not set');
    });

    test('shell-quotes substituted {args.file} tokens holding shell metacharacters without executing them', async ({ workspace, released }) => {
        const hostile = '.artifacts/lib/lib-$(touch PWNED).tgz';
        const { graph, recorded } = released({ 'lib/project.json': registry['lib/project.json'], [hostile]: 'archive' }, ['lib@1.0.0']);

        await releasePublish({ commands: [String.raw`printf '%s\n' {args.file} >> published.txt`], credentials: ['LIB_SECRET'] }, workspace.context({ graph, project: 'lib', target: 'nx-release-publish' }));

        expect([recorded('published.txt'), existsSync(join(workspace.root, 'PWNED'))]).toStrictEqual([[hostile], false]);
    });

    test('substitutes and shell-quotes structured argv command templates safely', async ({ workspace, released }) => {
        const hostile = '.artifacts/lib/lib-$(touch PWNED).tgz';
        const { graph, recorded } = released(
            {
                'lib/project.json': registry['lib/project.json'],
                'tools/write.mjs': "import { writeFileSync } from 'node:fs';\n\nwriteFileSync('published.txt', process.argv.slice(2).join('|'));\n",
                [hostile]: 'archive',
            },
            ['lib@1.0.0'],
        );

        await releasePublish({ commands: [[execPath, join(workspace.root, 'tools/write.mjs'), '--file={args.file}', '{args.version}', '{args.tag}', '{args.distTag}']], credentials: ['LIB_SECRET'] }, workspace.context({ graph, project: 'lib', target: 'nx-release-publish' }));

        expect([recorded('published.txt'), existsSync(join(workspace.root, 'PWNED'))]).toStrictEqual([[`--file=${hostile}|1.0.0|lib@1.0.0|latest`], false]);
    });

    test('derives distTag from the first prerelease identifier and cleans up {args.scratch} after running', async ({ workspace, released }) => {
        const { graph, recorded } = released(registry, ['lib@1.0.0-beta.2'], { projects: ['*'], projectsRelationship: 'independent', releaseTag: { strictPreid: false } });

        await releasePublish({ commands: [String.raw`printf '%s|%s\n' {args.distTag} {args.scratch} >> published.txt`], credentials: ['LIB_SECRET'] }, workspace.context({ graph, project: 'lib', target: 'nx-release-publish' }));

        const [line = ''] = recorded('published.txt');
        const [distTag, scratchDir = ''] = line.split('|');

        expect([distTag, scratchDir.length > 0, existsSync(scratchDir)]).toStrictEqual(['beta', true, false]);
    });

    test('skips release files whose version is already reported by VersionActions.readCurrentVersionFromRegistry', async ({ workspace, released, log }) => {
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
                'lib/project.json': Formatter.formatJson({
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

        await releasePublish({ commands: [COMMAND], credentials: ['LIB_SECRET'] }, workspace.context({ graph, project: 'lib', target: 'nx-release-publish' }));

        expect(recorded('published.txt')).toStrictEqual([]);
        expect(log).toHaveBeenCalledWith(expect.stringContaining('already holds 1.0.0'));
    });

    test.for([
        { version: '1.0.0', status: 200, published: [] },
        { version: '2.0.0-beta.1', status: 200, published: [] },
        { version: '0.9.0', status: 200, published: ['push|.artifacts/lib/lib-1.0.0.tgz|0.9.0|lib@0.9.0|latest'] },
        { version: '1.0.0', status: 403, published: [] },
    ])('uses exact npm membership for $version with registry response $status', async ({ version, status, published }, { workspace, released }) => {
        const name = '@test/lib';
        const versions = Record.fromIterableWith(['1.0.0', '2.0.0', '2.0.0-beta.1', '2.0.0-beta.2'], (entry) => [entry, { name, version: entry }]);
        const called = vi.fn<(request: Pick<IncomingMessage, 'method' | 'url'>) => void>();
        await using store = createServer((request, response) => {
            called(request);
            response.writeHead(status, { 'content-type': 'application/json' });
            response.end(Formatter.formatJson(status === 200 ? { _id: name, name, versions, 'dist-tags': { latest: '2.0.0', beta: '2.0.0-beta.2' } } : { error: 'Forbidden' }));
        }).listen(0, '127.0.0.1');
        await once(store, 'listening');
        const address = store.address();
        assert.ok(address !== null && typeof address !== 'string');
        workspace.install(import.meta.resolve('nx/package.json'), import.meta.resolve('@nx/js/package.json'));
        const { recorded } = released({ ...registry, 'lib/package.json': Formatter.formatJson({ name, version }) }, [`lib@${version}`], {
            projects: ['lib'],
            projectsRelationship: 'independent',
            releaseTag: { strictPreid: false },
            version: { currentVersionResolverMetadata: { registry: `http://127.0.0.1:${address.port}/` } },
        });
        const graph = await workspace.graph({});
        const result = await releasePublish({ commands: [COMMAND], credentials: ['LIB_SECRET'] }, workspace.context({ graph, project: 'lib', target: 'nx-release-publish' })).catch((error: unknown) => ({ error: Error.isError(error) ? error.message : error }));

        expect(result).toStrictEqual(status === 200 ? { success: true } : { error: `${name}@${version}: npm registry lookup failed` });
        expect(called).toHaveBeenCalledWith(expect.objectContaining({ method: 'GET', url: '/@test%2flib' }));
        expect(recorded('published.txt')).toStrictEqual(published);
    });
});
