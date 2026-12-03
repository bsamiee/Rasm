import type { ProjectNodesWithFiles } from '@nx/conformance/testing';
import rule from '@rasm/conformance/workspace-configuration';
import { Record } from 'effect';
import { describe, expect, it } from 'vitest';
import { project, reported, violations } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const installed = (packages: Record.ReadonlyRecord<string, string>) => Record.mapEntries(packages, (version, key) => [`npm:${key}`, { type: 'npm' as const, name: `npm:${key}` as const, data: { packageName: key.replace(/@[^@/]+$/u, ''), version } }]);

const checked = (nxJson: Readonly<Record<string, unknown>>, packages: Record.ReadonlyRecord<string, string>, ...projects: readonly ProjectNodesWithFiles[]) => violations(rule, undefined, { nxJson, externalNodes: installed(packages), projects });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace configuration', () => {
    it('allows a valid workspace with no release configuration', async () => {
        await expect(checked({ parallel: 4 }, {}, project('private-tool'))).resolves.toStrictEqual([]);
    });

    it('accepts valid settings, nx and its migration group at one version beside packages outside it, selected projects with or without release configuration, and empty release configuration outside the selection', async () => {
        await expect(
            checked(
                { parallel: 4, release: { groups: { libraries: { projects: ['tag:release'] }, tools: { projects: 'cli' } } } },
                { nx: '24.1.0', '@nx/devkit': '24.1.0', '@nx/conformance': '24.1.0', '@nx/key': '5.0.0', 'nx-cloud': '19.1.0', effect: '4.1.4' },
                project('lib', { tags: ['release'] }),
                project('cli', { release: { version: {} } }),
                project('app', { tags: ['os:darwin'], release: {} }),
            ),
        ).resolves.toStrictEqual([]);
    });

    it('reports schema, version alignment, and release selection findings independently', async () => {
        const rows = ['nx.json | nx.json data/parallel must be number', 'workspace | Installs nx and its migration group at 24.1.0 (nx, @nx/devkit); 24.0.6 (@nx/devkit); 23.0.0 (create-nx-workspace),', 'nx.json | nx.json release RELEASE_GROUP_MATCHES_NO_PROJECTS'];
        expect(reported(await checked({ parallel: 'many', release: { projects: ['missing'] } }, { nx: '24.1.0', '@nx/devkit': '24.1.0', '@nx/devkit@24.0.6': '24.0.6', 'create-nx-workspace': '23.0.0', '@nx/key': '5.0.0' }, project('lib')), rows)).toStrictEqual(rows);
    });

    it.each([
        { release: null, path: '/release' },
        { release: { groups: { libraries: null } }, path: '/release/groups/libraries' },
    ])('reports an invalid release object at $path without losing the version finding', async ({ release, path }) => {
        const rows = [`nx.json | nx.json data${path} must be object`, 'workspace | Installs nx and its migration group at 24.1.0 (nx); 24.0.6 (@nx/devkit),'];
        expect(reported(await checked({ release }, { nx: '24.1.0', '@nx/devkit': '24.0.6' }, project('lib')), rows)).toStrictEqual(rows);
    });

    it('reports release configuration outside the selection', async () => {
        const rows = ['app | app holds release configuration outside nx.json release projects'];
        expect(reported(await checked({ release: { projects: ['tag:release'] } }, {}, project('lib', { tags: ['release'] }), project('app', { release: { version: {} } }), project('cli', { tags: ['release'], release: { version: {} } })), rows)).toStrictEqual(rows);
    });

    it('reports the error nx release raises where release names neither projects nor groups and no public library holds a package.json', async () => {
        const rows = ['nx.json | nx.json release RELEASE_GROUP_MATCHES_NO_PROJECTS'];
        expect(reported(await checked({ release: {} }, {}, project('lib', { release: {} }), project('app')), rows)).toStrictEqual(rows);
    });
});
