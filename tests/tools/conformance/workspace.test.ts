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
            'app | app carries fabricated tag technology:dotnet, move it to project metadata instead',
            'app | app carries fabricated tag os:darwin, move it to project metadata instead',
            'app | app carries fabricated tag host:rhino, move it to project metadata instead',
            'app | app states invalid metadata.platforms ["macos"], use non-empty subset of darwin, linux, win32',
            'dup | dup states invalid metadata.platforms ["darwin","darwin"], use non-empty subset of darwin, linux, win32',
        ];

        expect(
            reported(await checked({ release: { projects: ['tag:release'] } }, {}, project('lib', { tags: ['release'] }), project('app', { tags: ['technology:dotnet', 'os:darwin', 'host:rhino'], metadata: { platforms: ['macos'] } }), project('dup', { metadata: { platforms: ['darwin', 'darwin'] } })), rows),
        ).toStrictEqual(rows);
    });

    it('reports settings outside the schema against nx.json and every version the migration group splits into', async () => {
        const rows = ['nx.json | nx.json ', 'workspace | Installs nx and its migration group at 24.2.0 (nx, @nx/devkit); 24.0.6 (@nx/devkit); 23.0.0 (create-nx-workspace),'];

        expect(reported(await checked({ parallel: 'many', release: { projects: ['lib'] } }, { nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/devkit@24.0.6': '24.0.6', 'create-nx-workspace': '23.0.0', '@nx/key': '5.0.0' }, project('lib', { release: {} })), rows)).toStrictEqual(rows);
    });

    it('reports release configuration outside the selection', async () => {
        const rows = ['app | app holds release configuration outside nx.json release projects'];

        expect(reported(await checked({ release: { projects: ['tag:release'] } }, {}, project('lib', { tags: ['release'] }), project('app', { release: { version: {} } }), project('cli', { tags: ['release'], release: { version: {} } })), rows)).toStrictEqual(rows);
    });

    it('reports the error nx release raises where release names neither projects nor groups and no public library holds a package.json', async () => {
        const rows = ['nx.json | nx.json release RELEASE_GROUP_MATCHES_NO_PROJECTS'];

        expect(reported(await checked({ release: {} }, {}, project('lib', { release: {} }), project('app')), rows)).toStrictEqual(rows);
    });

    it('reports invalid metadata.technologies and metadata.host', async () => {
        const rows = ['empty | empty states invalid metadata.technologies [], use non-empty unique strings', 'dup | dup states invalid metadata.technologies ["swift","swift"], use non-empty unique strings', 'blank | blank states invalid metadata.host "", use a non-empty string'];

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

    it('reports dist/package.json emission, resolveJsonModule on JS-emitting tsconfigs, broken workspace deps, asymmetric publishConfig exports/imports, and missing entrypoints or schemas', async () => {
        const rows = [
            'bad | bad emits libs/bad/dist/package.json, which breaks Node ESM package resolution inside dist',
            'bad | bad sets compilerOptions.resolveJsonModule in libs/bad/tsconfig.json while emitting JavaScript',
            'bad | bad lists dist/package.json in package.json files',
            'bad | bad depends on workspace package @test/missing, which no workspace project provides',
            'bad | bad publishConfig.exports is missing subpath "./extra" declared in exports',
            'bad | bad publishConfig.exports declares extra subpath "./stale" absent from exports',
            'bad | bad exports["./extra"] points to missing file libs/bad/missing.ts',
            'bad | bad declares imports without publishConfig.imports on a package with publishConfig.exports',
            'bad | bad executors entry "run" schema points to missing file libs/bad/executors/run/missing.json',
        ];
        const found = await violations(rule, undefined, {
            nxJson: { release: { projects: ['tag:release'] } },
            projects: [
                project('peer', { metadata: { js: { packageName: '@test/peer' } } }, ['index.ts']),
                project('good', { tags: ['release'], metadata: { js: { packageName: '@test/good' } } }, ['index.ts']),
                project('types-only', {}, ['index.ts']),
                project('bad', { metadata: { js: { packageName: '@test/bad' } } }, ['index.ts']),
            ],
            files: {
                'libs/peer/package.json': JSON.stringify({ name: '@test/peer', private: true }),
                'libs/good/package.json': JSON.stringify({
                    name: '@test/good',
                    version: '0.1.0',
                    license: 'MIT',
                    repository: { type: 'git', url: 'git+https://github.com/bsamiee/Rasm.git', directory: 'libs/good' },
                    files: ['dist/**/*.js', 'executors.json'],
                    imports: { '#/*': './*.ts' },
                    exports: { '.': './index.ts', './executors.json': './executors.json', './package.json': './package.json' },
                    publishConfig: { access: 'public', imports: { '#/*': './dist/*.js' }, exports: { '.': './dist/index.js', './executors.json': './executors.json', './package.json': './package.json' } },
                    dependencies: { '@test/peer': 'workspace:*' },
                    executors: './executors.json',
                }),
                'libs/good/tsconfig.json': JSON.stringify({ compilerOptions: { types: ['node'] } }),
                'libs/good/executors.json': JSON.stringify({ executors: { run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/schema.json' } } }),
                'libs/good/executors/run/schema.json': '{}',
                'libs/types-only/package.json': JSON.stringify({ name: '@test/types-only', private: true }),
                'libs/types-only/tsconfig.json': JSON.stringify({ compilerOptions: { resolveJsonModule: true, noEmit: true } }),
                'libs/bad/package.json': JSON.stringify({
                    name: '@test/bad',
                    version: '0.1.0',
                    license: 'MIT',
                    repository: { type: 'git', url: 'git+https://github.com/bsamiee/Rasm.git', directory: 'libs/bad' },
                    files: ['dist/**/*.js', './dist/package.json'],
                    imports: { '#/*': './*.ts' },
                    exports: { '.': './index.ts', './extra': './missing.ts' },
                    publishConfig: { access: 'public', exports: { '.': './dist/index.js', './stale': './dist/stale.js' } },
                    dependencies: { '@test/missing': 'workspace:*' },
                    executors: './executors.json',
                }),
                'libs/bad/dist/package.json': '{}',
                'libs/bad/tsconfig.json': JSON.stringify({ compilerOptions: { resolveJsonModule: true } }),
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
