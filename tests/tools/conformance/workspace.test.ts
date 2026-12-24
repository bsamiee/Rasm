import { execFileSync } from 'node:child_process';
import { devNull } from 'node:os';
import workspaceRule from '@rasm/conformance/workspace/rule';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { runRule } from '#/run-rule';

// --- [FIXTURES] ------------------------------------------------------------------------

const { it } = Workspace;

const installed = (packages: Record.ReadonlyRecord<string, string>) => Record.mapEntries(packages, (version, key) => [`npm:${key}`, { type: 'npm' as const, name: `npm:${key}` as const, data: { packageName: key.replace(/@[^\/@]+$/v, ''), version } }]);
const unapprovedTag = (sourceProject: string, tag: string) => ({ sourceProject, message: `carries unapproved tag ${tag}, state it as project metadata instead` });

// --- [TESTS] ---------------------------------------------------------------------------

describe('workspace', () => {
    it('reports an invalid release section by schema and still reports tags', async ({ workspace }) => {
        const invalid: unknown = expect.stringMatching(/^nx\.json\/release /v);

        await expect(runRule(workspace, workspaceRule, undefined, { files: { 'nx.json': { release: null } }, projects: { lib: { tags: ['unregistered'] } } })).resolves.toStrictEqual([{ file: 'nx.json', message: invalid }, unapprovedTag('lib', 'unregistered')]);
    });

    it('accepts tags nx.json releases by or Nx infers, valid metadata, one Nx version, and release projects nx.json selects', async ({ workspace }) => {
        await expect(
            runRule(workspace, workspaceRule, undefined, {
                files: { 'nx.json': { parallel: 4, release: { groups: { libraries: { projects: ['tag:release'] }, tools: { projects: 'cli' } } } }, 'libs/lib/package.json': { name: '@test/lib' } },
                externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/conformance': '24.2.0', '@nx/key': '5.0.0', 'nx-cloud': '19.1.0', effect: '4.2.0' }),
                projects: { lib: { tags: ['release', 'npm:public'], metadata: { technologies: ['typescript'] } }, cli: { tags: ['npm:private'], release: { version: {} } }, app: { metadata: { platforms: ['darwin'], host: 'rhino' }, release: {} } },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('refuses tags nx.json does not release by and metadata with an unknown platform, duplicates, an empty list, or a blank host', async ({ workspace }) => {
        const violations = await runRule(workspace, workspaceRule, undefined, {
            files: { 'nx.json': { release: { projects: ['tag:custom-tag'] } } },
            projects: {
                lib: { tags: ['custom-tag', 'release'], metadata: { technologies: ['typescript'], host: 'rhino' } },
                app: { tags: ['technology:dotnet'], metadata: { platforms: ['macos'] } },
                duplicated: { metadata: { platforms: ['darwin', 'darwin'], technologies: ['swift', 'swift'] } },
                empty: { metadata: { technologies: [] } },
                blank: { metadata: { host: '' } },
            },
        });

        const invalid: unknown = expect.stringMatching(/^states invalid metadata, .+/v);

        expect(violations).toStrictEqual([unapprovedTag('lib', 'release'), unapprovedTag('app', 'technology:dotnet'), ...['app', 'duplicated', 'empty', 'blank'].map((sourceProject) => ({ sourceProject, message: invalid }))]);
    });

    it('reports an invalid nx.json, split Nx versions, and release projects nx.json does not select', async ({ workspace }) => {
        const violations = await runRule(workspace, workspaceRule, undefined, {
            files: { 'nx.json': { parallel: 'many', release: { projects: ['tag:release'] } } },
            externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/devkit@24.0.6': '24.0.6', 'create-nx-workspace': '23.0.0', '@nx/key': '5.0.0' }),
            projects: { lib: { tags: ['release'] }, app: { release: { version: {} } } },
        });

        const parallel: unknown = expect.stringMatching(/^nx\.json\/parallel /v);

        expect(violations).toStrictEqual([
            { file: 'nx.json', message: parallel },
            { workspaceViolation: true, message: 'Installs nx and its migration group at 24.2.0 (nx, @nx/devkit); 24.0.6 (@nx/devkit); 23.0.0 (create-nx-workspace), move each to one version' },
            { sourceProject: 'app', message: 'holds release configuration outside nx.json release projects, select the project or drop it' },
        ]);
    });

    it('reports a release section that matches no project by its error code', async ({ workspace }) => {
        const unmatched: unknown = expect.stringMatching(/^release RELEASE_GROUP_MATCHES_NO_PROJECTS /v);

        await expect(runRule(workspace, workspaceRule, undefined, { files: { 'nx.json': { release: {} } }, projects: { lib: { release: {} }, app: {} } })).resolves.toStrictEqual([{ file: 'nx.json', message: unmatched }]);
    });

    it('reports files git tracks under an ignored folder and skips tracked files and submodules', async ({ workspace }) => {
        const git = (args: readonly string[], input = '') => execFileSync(...workspace.spawned('git', args, { env: { GIT_CONFIG_GLOBAL: devNull, GIT_CONFIG_NOSYSTEM: '1' }, input }));
        git(['init', '--quiet']);
        const blob = git(['hash-object', '-w', '--stdin'], 'cached\n').toString().trim();
        git(['update-index', '--index-info'], [`100644 ${blob} 0\tignored/leaked.txt`, `100644 ${blob} 0\tlibs/lib/entry.ts`, `160000 ${blob} 0\tignored/sub`, ''].join('\n'));

        await expect(runRule(workspace, workspaceRule, undefined, { files: { '.gitignore': 'ignored/\n' } })).resolves.toStrictEqual([{ file: 'ignored/leaked.txt', message: 'is tracked by git while matched by .gitignore, untrack it or refine .gitignore so Nx hashes it consistently' }]);
    });
});
