import { resolveRule } from '@nx/conformance/resolve-rule';
import { convertToReadOnly, createReadOnlyTree, createStubbedProjectGraphAndFileMapCache } from '@nx/conformance/testing';
import { DependencyType } from '@nx/devkit';
import { resetWorkspaceContext } from '@nx/devkit/internal';
import rule from '@rasm/conformance/boundaries/rule';
import { Effect } from 'effect';
import { assert, describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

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

        await expect(
            reported(data.ruleModule, LAYERS)(
                {
                    projects: {
                        core: { root: 'libs/typescript/core', projectFiles: ['index.ts'], depsItCreates: ['support', 'shared', 'app'] },
                        shared: { root: 'libs/rust/shared', projectFiles: ['lib.rs'] },
                        'dotnet-lib': { root: 'libs/dotnet/geom', projectFiles: ['Geom.cs'], depsItCreates: ['shared'] },
                        'cpp-lib': { root: 'libs/cpp/math', projectFiles: ['math.cpp'], depsItCreates: ['shared'] },
                        'py-lib': { root: 'libs/python/utils', projectFiles: ['utils.py'], depsItCreates: ['shared'] },
                        'swift-lib': { root: 'libs/swift/kit', projectFiles: ['Kit.swift'], depsItCreates: ['shared'] },
                        edge: { root: 'libs/edge', projectFiles: ['index.ts'], depsItCreates: [['app', DependencyType.implicit]] },
                        support: { root: 'tests/support/typescript', projectFiles: ['index.ts'], depsItCreates: ['app'] },
                        app: { root: 'products/apps/app', projectFiles: ['index.ts'], depsItCreates: ['shared', 'dotnet-lib', 'cpp-lib', 'py-lib', 'swift-lib'] },
                        panel: { root: 'products/apps/app/panel', projectFiles: ['index.ts'], depsItCreates: ['app', 'shared', 'kit'] },
                        kit: { root: 'products/shared/kit', projectFiles: ['index.ts'], depsItCreates: ['app'] },
                        other: { root: 'products/apps/other', projectFiles: ['index.ts'], depsItCreates: ['app'] },
                        site: { root: 'docs/site', projectFiles: ['index.ts'], depsItCreates: ['app'] },
                    },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('ignores pre-existing layer:* and scope:* tags so projects cannot spoof boundary membership', async () => {
        const rows = [
            'core | libs/typescript/core/index.ts | A project tagged with "layer:libs" can only depend on projects with tags: "layer:libs", "layer:tests/support" (found "app")',
            'other | products/apps/other/index.ts | A project tagged with "scope:products/apps/other" can only depend on projects with tags: "layer:libs", "layer:products/shared", "scope:products/apps/other" (found "app")',
        ];

        await expect(
            reported(rule, { layers: { 'libs/': { dependsOn: ['libs/', 'tests/support/'] }, 'products/': { dependsOn: ['libs/', 'products/shared/'], scoped: true } } })(
                {
                    projects: {
                        core: { root: 'libs/typescript/core', projectFiles: ['index.ts'], depsItCreates: ['app'] },
                        app: { root: 'products/apps/app', tags: ['layer:libs', 'scope:products/apps/other'], projectFiles: ['index.ts'] },
                        other: { root: 'products/apps/other', tags: ['layer:libs', 'scope:products/apps/app'], projectFiles: ['index.ts'], depsItCreates: ['app'] },
                    },
                },
                rows,
            ),
        ).resolves.toStrictEqual(rows);
    });

    it('normalizes returned severity to high', async () => {
        const result = await Effect.gen(function* () {
            const { tree } = yield* Effect.acquireRelease(
                Effect.promise(() => createReadOnlyTree()),
                ({ cleanup }) =>
                    Effect.sync(() => {
                        resetWorkspaceContext();
                        cleanup();
                    }),
            );
            const { projectGraph, fileMapCache } = yield* Effect.promise(() => createStubbedProjectGraphAndFileMapCache(tree, []));
            return yield* Effect.promise(() => rule.implementation({ tree: convertToReadOnly(tree), projectGraph, fileMapCache, ruleOptions: LAYERS }));
        }).pipe(Effect.scoped, Effect.runPromise);

        expect(result.severity).toBe('high');
    });
});
