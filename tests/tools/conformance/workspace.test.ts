import { execFileSync } from 'node:child_process';
import { devNull } from 'node:os';
import { joinPathFragments } from '@nx/devkit';
import workspaceRule from '@rasm/conformance/workspace/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { runRule } from '#/run-rule';

const { it } = Workspace;

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPTIONS = { allowedTags: ['release', 'npm:public', 'npm:private'] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const installed = (packages: Record.ReadonlyRecord<string, string>) => Record.mapEntries(packages, (version, key) => [`npm:${key}`, { type: 'npm' as const, name: `npm:${key}` as const, data: { packageName: key.replace(/@[^\/@]+$/v, ''), version } }]);
const unapprovedTag = (sourceProject: string, tag: string) => ({ sourceProject, message: `carries unapproved tag ${tag}, use an allowed tag or project metadata instead` });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace', () => {
    it('reports an invalid release section by schema and still reports tags', async ({ workspace }) => {
        const invalid: unknown = expect.stringMatching(/^nx\.json\/release /v);

        await expect(runRule(workspace, workspaceRule, OPTIONS, { files: { 'nx.json': { release: null } }, projects: { lib: { tags: ['unregistered'] } } })).resolves.toStrictEqual([{ file: 'nx.json', message: invalid }, unapprovedTag('lib', 'unregistered')]);
    });

    it('refuses collection entries without an implementation, with a missing or invalid schema, of Draft-07 and 2020-12 alike', async ({ workspace }) => {
        const plugin = { root: 'libs/plugin', tags: ['release'] };
        const manifest = { executors: './executors.json' };
        const file = joinPathFragments(plugin.root, manifest.executors);
        const violations = await runRule(workspace, workspaceRule, OPTIONS, {
            projects: { plugin },
            files: {
                'nx.json': { release: { projects: ['tag:release'] } },
                [joinPathFragments(plugin.root, 'package.json')]: manifest,
                [file]: {
                    executors: {
                        invalid: { implementation: './run' },
                        missingImpl: { implementation: './dist/executors/missing/executor#run', schema: './schema-ok.json' },
                        badSchema: { implementation: './dist/executors/ok/executor#run', schema: './schema-bad.json' },
                        directory: { implementation: './dist/executors/ok/executor#run', schema: './directory.json' },
                        validDraft7: { implementation: './dist/executors/ok/executor#run', schema: './schema-ok.json' },
                        valid2020: { implementation: './dist/executors/ok/executor#run', schema: './schema-2020.json' },
                    },
                },
                ...Record.mapKeys(
                    {
                        'executors/ok/executor.ts': '',
                        'directory.json/marker': '',
                        'schema-ok.json': { $schema: 'https://json-schema.org/draft-07/schema#', type: 'object', properties: {} },
                        'schema-2020.json': { $schema: 'https://json-schema.org/draft/2020-12/schema', type: 'object', properties: {} },
                        'schema-bad.json': { type: 'not-a-valid-json-schema-type' },
                    },
                    (path) => joinPathFragments(plugin.root, path),
                ),
            },
        });

        expect(violations).toStrictEqual(
            [
                expect.stringMatching(/^entry "invalid" has invalid collection entry, .+/v),
                'entry "missingImpl" names missing implementation ./dist/executors/missing/executor#run',
                expect.stringMatching(/^entry "badSchema" has invalid JSON Schema at libs\/plugin\/schema-bad\.json, .+/v),
                'entry "directory" names missing schema libs/plugin/directory.json',
            ].map((message: unknown) => ({ sourceProject: 'plugin', file, message })),
        );
    });

    it('accepts allowed tags, valid metadata, existing collections, one Nx version, and release projects nx.json selects', async ({ workspace }) => {
        await expect(
            runRule(workspace, workspaceRule, OPTIONS, {
                files: {
                    'nx.json': { parallel: 4, release: { groups: { libraries: { projects: ['tag:release'] }, tools: { projects: 'cli' } } } },
                    'libs/lib/package.json': { name: '@test/lib', executors: './executors.json' },
                    'libs/lib/executors.json': { executors: { run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/schema.json' } } },
                    'libs/lib/executors/run/executor.ts': '',
                    'libs/lib/executors/run/schema.json': { type: 'object' },
                },
                externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/conformance': '24.2.0', '@nx/key': '5.0.0', 'nx-cloud': '19.1.0', effect: '4.2.0' }),
                projects: { lib: { tags: ['release', 'npm:public'], metadata: { technologies: ['typescript'] } }, cli: { tags: ['npm:private'], release: { version: {} } }, app: { metadata: { platforms: ['darwin'], host: 'rhino' }, release: {} } },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('refuses tags outside the allowed list and metadata with an unknown platform, duplicates, an empty list, or a blank host', async ({ workspace }) => {
        const violations = await runRule(
            workspace,
            workspaceRule,
            { allowedTags: ['custom-tag'] },
            {
                files: { 'nx.json': { release: { projects: ['tag:custom-tag'] } } },
                projects: {
                    lib: { tags: ['custom-tag', 'release'], metadata: { technologies: ['typescript'], host: 'rhino' } },
                    app: { tags: ['technology:dotnet'], metadata: { platforms: ['macos'] } },
                    duplicated: { metadata: { platforms: ['darwin', 'darwin'], technologies: ['swift', 'swift'] } },
                    empty: { metadata: { technologies: [] } },
                    blank: { metadata: { host: '' } },
                },
            },
        );

        const invalid: unknown = expect.stringMatching(/^states invalid metadata, .+/v);

        expect(violations).toStrictEqual([unapprovedTag('lib', 'release'), unapprovedTag('app', 'technology:dotnet'), ...['app', 'duplicated', 'empty', 'blank'].map((sourceProject) => ({ sourceProject, message: invalid }))]);
    });

    it('reports an invalid nx.json, split Nx versions, missing or corrupt collections, and release projects nx.json does not select', async ({ workspace }) => {
        const violations = await runRule(workspace, workspaceRule, OPTIONS, {
            files: {
                'nx.json': { parallel: 'many', release: { projects: ['tag:release'] } },
                'libs/bad/package.json': { name: '@test/bad', executors: './executors.json', generators: './generators.json' },
                'libs/bad/executors.json': { executors: { alias: './dist/executors/alias/executor#execute', run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/missing.json' } } },
                'libs/bad/executors/run/executor.ts': '',
                'libs/corrupt/package.json': { name: '@test/corrupt', executors: './executors.json' },
                'libs/corrupt/executors.json': '{ invalid json',
            },
            externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/devkit@24.0.6': '24.0.6', 'create-nx-workspace': '23.0.0', '@nx/key': '5.0.0' }),
            projects: { lib: { tags: ['release'] }, bad: {}, corrupt: {}, app: { release: { version: {} } } },
        });

        const parallel: unknown = expect.stringMatching(/^nx\.json\/parallel /v);
        const corrupt: unknown = expect.stringMatching(/^executors collection does not parse, .+/v);

        expect(violations).toStrictEqual([
            { file: 'nx.json', message: parallel },
            { workspaceViolation: true, message: 'Installs nx and its migration group at 24.2.0 (nx, @nx/devkit); 24.0.6 (@nx/devkit); 23.0.0 (create-nx-workspace), move each to one version' },
            { sourceProject: 'bad', file: 'libs/bad/executors.json', message: 'entry "run" names missing schema libs/bad/executors/run/missing.json' },
            { sourceProject: 'bad', file: 'libs/bad/generators.json', message: 'generators names a missing collection' },
            { sourceProject: 'corrupt', file: 'libs/corrupt/executors.json', message: corrupt },
            { sourceProject: 'app', message: 'holds release configuration outside nx.json release projects, select the project or drop it' },
        ]);
    });

    it('reports a release section that matches no project by its error code', async ({ workspace }) => {
        const unmatched: unknown = expect.stringMatching(/^release RELEASE_GROUP_MATCHES_NO_PROJECTS /v);

        await expect(runRule(workspace, workspaceRule, OPTIONS, { files: { 'nx.json': { release: {} } }, projects: { lib: { release: {} }, app: {} } })).resolves.toStrictEqual([{ file: 'nx.json', message: unmatched }]);
    });

    it('reports files git tracks under an ignored folder and skips tracked files and submodules', async ({ workspace }) => {
        const git = (args: readonly string[], input = '') => execFileSync(...workspace.spawned('git', args, { env: { GIT_CONFIG_GLOBAL: devNull, GIT_CONFIG_NOSYSTEM: '1' }, input }));
        git(['init', '--quiet']);
        const blob = git(['hash-object', '-w', '--stdin'], 'cached\n').toString().trim();
        git(['update-index', '--index-info'], [`100644 ${blob} 0\tignored/leaked.txt`, `100644 ${blob} 0\tlibs/lib/entry.ts`, `160000 ${blob} 0\tignored/sub`, ''].join('\n'));

        await expect(runRule(workspace, workspaceRule, OPTIONS, { files: { '.gitignore': 'ignored/\n' } })).resolves.toStrictEqual([{ file: 'ignored/leaked.txt', message: 'is tracked by git while matched by .gitignore, untrack it or refine .gitignore so Nx hashes it consistently' }]);
    });

    it('refuses runtime inputs in nx.json naming a machine, user, or local install and accepts portable ones', async ({ workspace }) => {
        const violations = await runRule(workspace, workspaceRule, OPTIONS, {
            files: {
                'nx.json': {
                    namedInputs: { xcode: [{ runtime: 'sw_vers -buildVersion' }, { runtime: 'xcodebuild -version' }, { runtime: 'uname -sm' }, { runtime: 'uname -n' }] },
                    targetDefaults: { build: { inputs: [{ runtime: '/nix/store/aw88kfxqdfn0b5nm0phckrs3izp272w4-tool/bin/tool --version' }, { runtime: 'hostname' }, { runtime: 'whoami' }, { runtime: 'id -un' }, { runtime: '/opt/homebrew/bin/tool' }, { runtime: '/Users/dev/bin/tool' }] } },
                },
            },
        });

        expect(violations).toStrictEqual(
            [
                ['namedInputs.xcode.0', 'sw_vers -buildVersion'],
                ['namedInputs.xcode.3', 'uname -n'],
                ['targetDefaults.build.inputs.1', 'hostname'],
                ['targetDefaults.build.inputs.2', 'whoami'],
                ['targetDefaults.build.inputs.3', 'id -un'],
                ['targetDefaults.build.inputs.4', '/opt/homebrew/bin/tool'],
                ['targetDefaults.build.inputs.5', '/Users/dev/bin/tool'],
            ].map(([at, runtime]) => ({ file: 'nx.json', message: `${at} uses machine-specific runtime input "${runtime}", drop machine-local commands or paths` })),
        );
    });
});
