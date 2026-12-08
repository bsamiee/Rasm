import { resolveRule } from '@nx/conformance/resolve-rule';
import rule from '@rasm/conformance/workspace';
import { Record } from 'effect';
import { assert, describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const checked = reported(rule, undefined);

const installed = (packages: Record.ReadonlyRecord<string, string>) => Record.mapEntries(packages, (version, key) => [`npm:${key}`, { type: 'npm' as const, name: `npm:${key}` as const, data: { packageName: key.replace(/@[^@/]+$/u, ''), version } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace', () => {
    it('accepts valid settings, nx and its migration group at one version, bare release and docker tags, selected projects with or without release configuration, and empty release configuration outside the selection', async () => {
        await expect(
            checked(
                {
                    files: { 'nx.json': { parallel: 4, release: { groups: { libraries: { projects: ['tag:release'] }, tools: { projects: 'cli' } } } } },
                    externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/conformance': '24.2.0', '@nx/key': '5.0.0', 'nx-cloud': '19.1.0', effect: '4.2.0' }),
                    projects: { lib: { tags: ['release'], metadata: { technologies: ['typescript'] } }, cli: { release: { version: {} } }, app: { tags: ['docker'], metadata: { platforms: ['darwin'], host: 'rhino' }, release: {} } },
                },
                [],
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

        await expect(
            checked(
                {
                    files: { 'nx.json': { release: { projects: ['tag:release'] } } },
                    projects: { lib: { tags: ['release'] }, app: { tags: ['technology:dotnet', 'os:darwin', 'host:rhino'], metadata: { platforms: ['macos'] } }, dup: { metadata: { platforms: ['darwin', 'darwin'] } } },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('reports settings outside the schema against nx.json and every version the migration group splits into', async () => {
        const rows = ['nx.json | nx.json/parallel ', 'Installs nx and its migration group at 24.2.0 (nx, @nx/devkit); 24.0.6 (@nx/devkit); 23.0.0 (create-nx-workspace),'];

        await expect(
            checked(
                {
                    files: { 'nx.json': { parallel: 'many', release: { projects: ['lib'] } } },
                    externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/devkit@24.0.6': '24.0.6', 'create-nx-workspace': '23.0.0', '@nx/key': '5.0.0' }),
                    projects: { lib: { release: {} } },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('reports release configuration outside the selection', async () => {
        const rows = ['app | holds release configuration outside nx.json release projects'];

        await expect(checked({ files: { 'nx.json': { release: { projects: ['tag:release'] } } }, projects: { lib: { tags: ['release'] }, app: { release: { version: {} } }, cli: { tags: ['release'], release: { version: {} } } } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports the error nx release raises where release names neither projects nor groups and no public library holds a package.json', async () => {
        const rows = ['nx.json | release RELEASE_GROUP_MATCHES_NO_PROJECTS'];

        await expect(checked({ files: { 'nx.json': { release: {} } }, projects: { lib: { release: {} }, app: {} } }, rows)).resolves.toStrictEqual(rows);
    });

    it('reports invalid metadata.technologies and metadata.host', async () => {
        const rows = ['empty | states invalid metadata, Missing key\n  at ["technologies"][0]', 'dup | states invalid metadata, Expected an array with unique items\n  at ["technologies"]', 'blank | states invalid metadata, Expected a value with a length of at least 1\n  at ["host"]'];

        await expect(
            checked(
                {
                    files: { 'nx.json': { release: { projects: ['tag:release'] } } },
                    projects: { lib: { tags: ['release'], metadata: { technologies: ['typescript'], host: 'rhino' } }, empty: { metadata: { technologies: [] } }, dup: { metadata: { technologies: ['swift', 'swift'] } }, blank: { metadata: { host: '' } } },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('reports a package.json inside an outDir, exports disagreeing with publishConfig.exports, and missing entry points or schemas', async () => {
        const rows = [
            'bad | libs/bad/dist/package.json | sits in an outDir, where it breaks Node ESM package resolution',
            'bad | libs/bad/package.json | exports and publishConfig.exports disagree on subpath "./extra"',
            'bad | libs/bad/package.json | exports and publishConfig.exports disagree on subpath "./stale"',
            'bad | libs/bad/package.json | exports names missing file libs/bad/missing.ts',
            'bad | libs/bad/executors.json | entry "run" names missing schema libs/bad/executors/run/missing.json',
        ];

        await expect(
            checked(
                {
                    projects: { good: { tags: ['release'], projectFiles: ['index.ts'] }, bad: { projectFiles: ['index.ts'] } },
                    files: {
                        'nx.json': { release: { projects: ['tag:release'] } },
                        'libs/good/package.json': {
                            name: '@test/good',
                            imports: { '#/*': './*.ts' },
                            exports: { '.': './index.ts', './executors.json': './executors.json', './package.json': './package.json' },
                            publishConfig: { imports: { '#/*': './dist/*.js' }, exports: { '.': './dist/index.js', './executors.json': './executors.json', './package.json': './package.json' } },
                            executors: './executors.json',
                        },
                        'libs/good/tsconfig.json': { compilerOptions: { types: ['node'] } },
                        'libs/good/executors.json': { executors: { run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/schema.json' } } },
                        'libs/good/executors/run/schema.json': {},
                        'libs/bad/package.json': {
                            name: '@test/bad',
                            exports: { '.': './index.ts', './extra': './missing.ts' },
                            publishConfig: { exports: { '.': './dist/index.js', './stale': './dist/stale.js' } },
                            executors: './executors.json',
                        },
                        'libs/bad/dist/package.json': {},
                        'libs/bad/tsconfig.json': { compilerOptions: { outDir: 'dist' } },
                        'libs/bad/executors.json': { executors: { alias: './dist/executors/alias/executor#execute', run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/missing.json' } } },
                    },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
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
