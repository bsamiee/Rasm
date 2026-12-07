import { resolveRule } from '@nx/conformance/resolve-rule';
import { DependencyType } from '@nx/devkit';
import rule from '@rasm/conformance/boundaries';
import { assert, describe, expect, it } from 'vitest';
import { project, reported, violations } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYERS = { layers: { libs: { dependsOn: ['libs', 'tests/support'] }, products: { dependsOn: ['libs', 'products/shared'], scoped: true } } };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('boundaries', () => {
    it('holds each dependency across all languages to the layers its deepest named folder lists using ephemeral in-memory tags', async () => {
        const rows = [
            'core | libs/typescript/core/index.ts | A project tagged with "layer:libs" can only depend on projects with tags: "layer:libs", "layer:tests/support" (found "app")',
            'edge | A project tagged with "layer:libs" can only depend on projects with tags: "layer:libs", "layer:tests/support" (found "app")',
            'other | products/apps/other/index.ts | A project tagged with "scope:products/apps/other" can only depend on projects with tags: "layer:libs", "layer:products/shared", "scope:products/apps/other" (found "app")',
        ];
        const { data, error } = await resolveRule({ rule: './tools/conformance/boundaries/rule.ts', options: LAYERS });
        assert(data !== null, String(error));

        const found = await violations(data.ruleModule, LAYERS, {
            projects: [
                project('core', { root: 'libs/typescript/core' }, ['index.ts'], ['support', 'shared', 'app']),
                project('shared', { root: 'libs/rust/shared' }, ['lib.rs']),
                project('dotnet-lib', { root: 'libs/dotnet/geom' }, ['Geom.cs'], ['shared']),
                project('cpp-lib', { root: 'libs/cpp/math' }, ['math.cpp'], ['shared']),
                project('py-lib', { root: 'libs/python/utils' }, ['utils.py'], ['shared']),
                project('swift-lib', { root: 'libs/swift/kit' }, ['Kit.swift'], ['shared']),
                project('edge', { root: 'libs/edge' }, ['index.ts'], [['app', DependencyType.implicit]]),
                project('support', { root: 'tests/support/typescript' }, ['index.ts'], ['app']),
                project('app', { root: 'products/apps/app' }, ['index.ts'], ['shared', 'dotnet-lib', 'cpp-lib', 'py-lib', 'swift-lib']),
                project('panel', { root: 'products/apps/app/panel' }, ['index.ts'], ['app', 'shared', 'kit']),
                project('kit', { root: 'products/shared/kit' }, ['index.ts'], ['app']),
                project('other', { root: 'products/apps/other' }, ['index.ts'], ['app']),
                project('site', { root: 'docs/site' }, ['index.ts'], ['app']),
            ],
        });

        expect(reported(found, rows)).toStrictEqual(rows);
    });

    it('ignores pre-existing layer:* and scope:* tags so projects cannot spoof boundary membership', async () => {
        const rows = [
            'core | libs/typescript/core/index.ts | A project tagged with "layer:libs" can only depend on projects with tags: "layer:libs", "layer:tests/support" (found "app")',
            'other | products/apps/other/index.ts | A project tagged with "scope:products/apps/other" can only depend on projects with tags: "layer:libs", "layer:products/shared", "scope:products/apps/other" (found "app")',
        ];

        const found = await violations(
            rule,
            { layers: { 'libs/': { dependsOn: ['libs/', 'tests/support/'] }, 'products/': { dependsOn: ['libs/', 'products/shared/'], scoped: true } } },
            {
                projects: [
                    project('core', { root: 'libs/typescript/core' }, ['index.ts'], ['app']),
                    project('app', { root: 'products/apps/app', tags: ['layer:libs', 'scope:products/apps/other'] }, ['index.ts']),
                    project('other', { root: 'products/apps/other', tags: ['layer:libs', 'scope:products/apps/app'] }, ['index.ts'], ['app']),
                ],
            },
        );

        expect(reported(found, rows)).toStrictEqual(rows);
    });
});
