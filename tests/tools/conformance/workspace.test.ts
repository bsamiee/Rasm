import { resolveRule } from '@nx/conformance/resolve-rule';
import type { ProjectNodesWithFiles } from '@nx/conformance/testing';
import rule from '@rasm/conformance/workspace';
import { Record } from 'effect';
import { assert, describe, expect, it } from 'vitest';
import { project, reported, violations } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const installed = (packages: Record.ReadonlyRecord<string, string>) => Record.mapEntries(packages, (version, key) => [`npm:${key}`, { type: 'npm' as const, name: `npm:${key}` as const, data: { packageName: key.replace(/@[^@/]+$/u, ''), version } }]);

const checked = (nxJson: Readonly<Record<string, unknown>>, packages: Record.ReadonlyRecord<string, string>, ...projects: readonly ProjectNodesWithFiles[]) => violations(rule, undefined, { nxJson, externalNodes: installed(packages), projects });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace', () => {
    it('accepts valid settings, nx and its migration group at one version, bare release and docker tags, selected projects with or without release configuration, and empty release configuration outside the selection', async () => {
        await expect(
            checked(
                { parallel: 4, release: { groups: { libraries: { projects: ['tag:release'] }, tools: { projects: 'cli' } } } },
                { nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/conformance': '24.2.0', '@nx/key': '5.0.0', 'nx-cloud': '19.1.0', effect: '4.2.0' },
                project('lib', { tags: ['release'], metadata: { technologies: ['typescript'] } }),
                project('cli', { release: { version: {} } }),
                project('app', { tags: ['docker'], metadata: { platforms: ['darwin'], host: 'rhino' }, release: {} }),
            ),
        ).resolves.toStrictEqual([]);
    });

    it('reports fabricated technology:*, os:*, and host:* tags and invalid metadata.platforms', async () => {
        const rows = [
            'app | carries fabricated tag technology:dotnet, move it to project metadata instead',
            'app | carries fabricated tag os:darwin, move it to project metadata instead',
            'app | carries fabricated tag host:rhino, move it to project metadata instead',
            'app | states invalid metadata, Expected "darwin" | "linux" | "win32"\n  at ["platforms"][0]',
            'dup | states invalid metadata, Expected an array with unique items\n  at ["platforms"]',
        ];

        expect(
            reported(await checked({ release: { projects: ['tag:release'] } }, {}, project('lib', { tags: ['release'] }), project('app', { tags: ['technology:dotnet', 'os:darwin', 'host:rhino'], metadata: { platforms: ['macos'] } }), project('dup', { metadata: { platforms: ['darwin', 'darwin'] } })), rows),
        ).toStrictEqual(rows);
    });

    it('reports settings outside the schema against nx.json and every version the migration group splits into', async () => {
        const rows = ['nx.json | nx.json/parallel ', 'Installs nx and its migration group at 24.2.0 (nx, @nx/devkit); 24.0.6 (@nx/devkit); 23.0.0 (create-nx-workspace),'];

        expect(reported(await checked({ parallel: 'many', release: { projects: ['lib'] } }, { nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/devkit@24.0.6': '24.0.6', 'create-nx-workspace': '23.0.0', '@nx/key': '5.0.0' }, project('lib', { release: {} })), rows)).toStrictEqual(rows);
    });

    it('reports release configuration outside the selection', async () => {
        const rows = ['app | holds release configuration outside nx.json release projects'];

        expect(reported(await checked({ release: { projects: ['tag:release'] } }, {}, project('lib', { tags: ['release'] }), project('app', { release: { version: {} } }), project('cli', { tags: ['release'], release: { version: {} } })), rows)).toStrictEqual(rows);
    });

    it('reports the error nx release raises where release names neither projects nor groups and no public library holds a package.json', async () => {
        const rows = ['nx.json | release RELEASE_GROUP_MATCHES_NO_PROJECTS'];

        expect(reported(await checked({ release: {} }, {}, project('lib', { release: {} }), project('app')), rows)).toStrictEqual(rows);
    });

    it('reports invalid metadata.technologies and metadata.host', async () => {
        const rows = ['empty | states invalid metadata, Missing key\n  at ["technologies"][0]', 'dup | states invalid metadata, Expected an array with unique items\n  at ["technologies"]', 'blank | states invalid metadata, Expected a value with a length of at least 1\n  at ["host"]'];

        expect(
            reported(
                await checked(
                    { release: { projects: ['tag:release'] } },
                    {},
                    project('lib', { tags: ['release'], metadata: { technologies: ['typescript'], host: 'rhino' } }),
                    project('empty', { metadata: { technologies: [] } }),
                    project('dup', { metadata: { technologies: ['swift', 'swift'] } }),
                    project('blank', { metadata: { host: '' } }),
                ),
                rows,
            ),
        ).toStrictEqual(rows);
    });

    it('reports a package.json inside an outDir, exports disagreeing with publishConfig.exports, and missing entry points or schemas', async () => {
        const rows = [
            'bad | libs/bad/dist/package.json | sits in an outDir, where it breaks Node ESM package resolution',
            'bad | libs/bad/package.json | exports and publishConfig.exports disagree on subpath "./extra"',
            'bad | libs/bad/package.json | exports and publishConfig.exports disagree on subpath "./stale"',
            'bad | libs/bad/package.json | exports names missing file libs/bad/missing.ts',
            'bad | libs/bad/executors.json | entry "run" names missing schema libs/bad/executors/run/missing.json',
        ];
        const found = await violations(rule, undefined, {
            nxJson: { release: { projects: ['tag:release'] } },
            projects: [project('good', { tags: ['release'] }, ['index.ts']), project('bad', {}, ['index.ts'])],
            files: {
                'libs/good/package.json': JSON.stringify({
                    name: '@test/good',
                    imports: { '#/*': './*.ts' },
                    exports: { '.': './index.ts', './executors.json': './executors.json', './package.json': './package.json' },
                    publishConfig: { imports: { '#/*': './dist/*.js' }, exports: { '.': './dist/index.js', './executors.json': './executors.json', './package.json': './package.json' } },
                    executors: './executors.json',
                }),
                'libs/good/tsconfig.json': JSON.stringify({ compilerOptions: { types: ['node'] } }),
                'libs/good/executors.json': JSON.stringify({ executors: { run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/schema.json' } } }),
                'libs/good/executors/run/schema.json': '{}',
                'libs/bad/package.json': JSON.stringify({
                    name: '@test/bad',
                    exports: { '.': './index.ts', './extra': './missing.ts' },
                    publishConfig: { exports: { '.': './dist/index.js', './stale': './dist/stale.js' } },
                    executors: './executors.json',
                }),
                'libs/bad/dist/package.json': '{}',
                'libs/bad/tsconfig.json': JSON.stringify({ compilerOptions: { outDir: 'dist' } }),
                'libs/bad/executors.json': JSON.stringify({ executors: { alias: './dist/executors/alias/executor#execute', run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/missing.json' } } }),
            },
        });

        expect(reported(found, rows)).toStrictEqual(rows);
    });

    it('resolves all four conformance rules cleanly via @nx/conformance/resolve-rule with ESM default exports', async () => {
        const specs = [{ rule: './tools/conformance/workspace/rule.ts' }, { rule: './tools/conformance/targets/rule.ts' }, { rule: './tools/conformance/tasks/rule.ts' }, { rule: './tools/conformance/boundaries/rule.ts', options: { layers: { libs: { dependsOn: ['libs'] } } } }] as const;

        const loaded = await Promise.all(specs.map((spec) => resolveRule(spec)));

        loaded.forEach(({ data, error }) => {
            assert(data !== null, String(error));
        });

        expect(loaded.map(({ data }) => data?.ruleModule.name)).toStrictEqual(['workspace', 'targets', 'tasks', 'boundaries']);
    });
});
