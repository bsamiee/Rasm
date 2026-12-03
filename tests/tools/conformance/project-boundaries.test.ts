import { resolveRule } from '@nx/conformance/resolve-rule';
import { DependencyType } from '@nx/devkit';
import { assert, describe, expect, it } from 'vitest';
import { project, reported, violations } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYERS = { layers: { libs: { dependsOn: ['libs', 'tests/support'] }, products: { dependsOn: ['libs'], scoped: true } } };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('project boundaries', () => {
    it('holds each code dependency of a project to the layers its deepest named folder lists, a scoped layer adding the projects of its outermost project there', async () => {
        const rows = ['core | A project tagged with "layer:libs" can only depend on projects with tags: "layer:libs", "layer:tests/support" (found "app")', 'other | A project tagged with "scope:products/apps/other" can only depend on projects with tags: "layer:libs", "scope:products/apps/other" (found "app")'];
        const { data, error } = await resolveRule({ rule: './tools/conformance/project-boundaries/index.ts', options: LAYERS });
        assert(data !== null, String(error));

        const found = await violations(data.ruleModule, LAYERS, {
            projects: [
                project('core', { root: 'libs/core' }, ['index.ts'], ['support', 'shared', 'app']),
                project('shared', { root: 'libs/shared' }, ['index.ts']),
                project('edge', { root: 'libs/edge' }, ['index.ts'], [['app', DependencyType.implicit]]),
                project('support', { root: 'tests/support/typescript' }, ['index.ts'], ['app']),
                project('app', { root: 'products/apps/app', tags: ['layer:libs', 'scope:products/apps/other'] }, ['index.ts'], ['shared']),
                project('panel', { root: 'products/apps/app/panel' }, ['index.ts'], ['app', 'shared']),
                project('other', { root: 'products/apps/other' }, ['index.ts'], ['app']),
                project('site', { root: 'docs/site' }, ['index.ts'], ['app']),
            ],
        });

        expect(reported(found, rows)).toStrictEqual(rows);
    });

    it('checks inferred implicit edges for selected projects while preserving declared operational dependencies', async () => {
        const options = { ...LAYERS, inferredImplicitDependenciesFrom: ['tag:compiled'] };
        const { data, error } = await resolveRule({ rule: './tools/conformance/project-boundaries/index.ts', options });
        assert(data !== null, String(error));

        const found = await violations(data.ruleModule, options, {
            projects: [
                project(
                    'core',
                    { tags: ['compiled'], implicitDependencies: ['fixture'] },
                    ['package.json'],
                    [
                        ['app', DependencyType.implicit],
                        ['fixture', DependencyType.implicit],
                    ],
                ),
                project('tool', {}, ['package.json'], [['app', DependencyType.implicit]]),
                project('app', { root: 'products/app' }),
                project('fixture', { root: 'products/fixture' }),
            ],
        });

        expect(found.map(({ sourceProject, message }) => [sourceProject, message])).toStrictEqual([['core', 'A project tagged with "layer:libs" can only depend on projects with tags: "layer:libs", "layer:tests/support" (found "app")']]);
    });
});
