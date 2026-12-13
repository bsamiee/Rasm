import { resolveRule } from '@nx/conformance/resolve-rule';
import { DependencyType } from '@nx/devkit';
import { assert, describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYERS = {
    layers: {
        libs: { dependsOn: ['libs'] },
        products: { dependsOn: ['libs', 'products/shared'], scoped: true },
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const loaded = await resolveRule({ rule: './tools/conformance/boundaries/rule.ts', options: LAYERS });
assert(loaded.data !== null, String(loaded.error));
const { ruleModule } = loaded.data;
const layered = reported(ruleModule, LAYERS);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('boundaries', () => {
    it('attributes a tag violation to the importing source when the layer allows app imports', async () => {
        await expect(
            reported(ruleModule, {
                layers: { tests: { dependsOn: ['products'], allowApps: true } },
                depConstraints: [{ sourceTag: 'isolated', notDependOnProjectsWithTags: ['private'] }],
            })({
                projects: {
                    app: { root: 'products/client', type: 'app', tags: ['private'] },
                    suite: { root: 'tests/client', tags: ['isolated'], projectFiles: ['suite.test.ts', 'package.json'], depsItCreates: ['app'] },
                },
            }),
        ).resolves.toStrictEqual([{ sourceProject: 'suite', file: 'tests/client/suite.test.ts', message: 'A project tagged with "isolated" cannot depend on any projects with tags: "private" (found "app")' }]);
    });

    it('includes the layer-root project in the same scope as its descendants', async () => {
        await expect(
            reported(ruleModule, { layers: { products: { dependsOn: [], scoped: true } } })({
                projects: {
                    outer: { root: 'products', projectFiles: ['entry.ts'], depsItCreates: ['child'] },
                    child: { root: 'products/child', projectFiles: ['entry.ts'] },
                },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('does not apply a real layer’s constraints to unclassified projects', async () => {
        const violations = await reported(ruleModule, { layers: { __unconstrained: { dependsOn: [] }, libs: { dependsOn: ['libs'] } } })({
            projects: {
                library: { root: 'libs/library' },
                unrelated: { root: 'docs/example', projectFiles: ['reader.ts'], depsItCreates: ['library'] },
                isolated: { root: '__unconstrained/plugin', projectFiles: ['plugin.ts'], depsItCreates: ['library'] },
            },
        });

        expect(violations).toStrictEqual([{ sourceProject: 'isolated', file: '__unconstrained/plugin/plugin.ts', message: 'A project tagged with "layer:__unconstrained" cannot depend on any projects with tags (found "library")' }]);
    });

    it('holds each dependency across all languages to the layers its deepest named folder lists using ephemeral in-memory tags', async () => {
        const expected = [
            { sourceProject: 'core', file: 'libs/typescript/core/index.ts', message: 'A project tagged with "layer:libs" can only depend on projects with tags: "layer:libs" (found "app")' },
            { sourceProject: 'edge', message: 'A project tagged with "layer:libs" can only depend on projects with tags: "layer:libs" (found "app")' },
            { sourceProject: 'other', file: 'products/apps/other/index.ts', message: 'A project tagged with "scope:products/apps/other" can only depend on projects with tags: "layer:libs", "layer:products/shared", "scope:products/apps/other" (found "app")' },
        ];
        const violations = await layered({
            projects: {
                core: { root: 'libs/typescript/core', projectFiles: ['index.ts'], depsItCreates: ['shared', 'app'] },
                shared: { root: 'libs/rust/shared', projectFiles: ['lib.rs'] },
                'dotnet-lib': { root: 'libs/dotnet/geom', projectFiles: ['Geom.cs'], depsItCreates: ['shared'] },
                'cpp-lib': { root: 'libs/cpp/math', projectFiles: ['math.cpp'], depsItCreates: ['shared'] },
                'py-lib': { root: 'libs/python/data', projectFiles: ['data.py'], depsItCreates: ['shared'] },
                'swift-lib': { root: 'libs/swift/kit', projectFiles: ['Kit.swift'], depsItCreates: ['shared'] },
                edge: { root: 'libs/edge', projectFiles: ['index.ts'], depsItCreates: [['app', DependencyType.implicit]] },
                compiled: { root: 'libs/compiled', metadata: { compilerDependencies: ['products/analyzer'] }, depsItCreates: [['analyzer', DependencyType.implicit]] },
                analyzer: { root: 'products/analyzer' },
                app: { root: 'products/apps/app', projectFiles: ['index.ts'], depsItCreates: ['shared', 'dotnet-lib', 'cpp-lib', 'py-lib', 'swift-lib'] },
                panel: { root: 'products/apps/app/panel', projectFiles: ['index.ts'], depsItCreates: ['app', 'shared', 'kit'] },
                kit: { root: 'products/shared/kit', projectFiles: ['index.ts'], depsItCreates: ['app'] },
                other: { root: 'products/apps/other', projectFiles: ['index.ts'], depsItCreates: ['app'] },
                site: { root: 'docs/site', projectFiles: ['index.ts'], depsItCreates: ['app'] },
            },
        });

        expect(new Set(violations)).toStrictEqual(new Set(expected));
    });

    it('preserves real tags to reject npm:public depending on npm:private while stripping spoofed layer:* and scope:* tags', async () => {
        const expected = [
            { sourceProject: 'pub', file: 'libs/typescript/pub/entry.ts', message: 'A project tagged with "npm:public" cannot depend on any projects with tags: "npm:private" (found "priv")' },
            { sourceProject: 'core', file: 'libs/typescript/core/entry.ts', message: 'A project tagged with "layer:libs" can only depend on projects with tags: "layer:libs" (found "app")' },
            { sourceProject: 'other', file: 'products/apps/other/entry.ts', message: 'A project tagged with "scope:products/apps/other" can only depend on projects with tags: "layer:libs", "layer:products/shared", "scope:products/apps/other" (found "app")' },
        ];

        const violations = await reported(ruleModule, {
            layers: {
                'libs/': { dependsOn: ['libs/'] },
                'products/': { dependsOn: ['libs/', 'products/shared/'], scoped: true },
            },
        })({
            projects: {
                pub: { root: 'libs/typescript/pub', tags: ['npm:public', 'layer:products'], projectFiles: ['entry.ts'], depsItCreates: ['priv'] },
                priv: { root: 'libs/typescript/priv', tags: ['npm:private'], projectFiles: ['entry.ts'], depsItCreates: ['pub-leaf'] },
                'pub-leaf': { root: 'libs/typescript/pub-leaf', tags: ['npm:public'], projectFiles: ['entry.ts'] },
                core: { root: 'libs/typescript/core', projectFiles: ['entry.ts'], depsItCreates: ['app'] },
                app: { root: 'products/apps/app', tags: ['layer:libs', 'scope:products/apps/other'], projectFiles: ['entry.ts'] },
                other: { root: 'products/apps/other', tags: ['layer:libs', 'scope:products/apps/app'], projectFiles: ['entry.ts'], depsItCreates: ['app'] },
            },
        });

        expect(new Set(violations)).toStrictEqual(new Set(expected));
    });

    it('detects circular dependencies in unconstrained projects while allowing test suites to import apps under test', async () => {
        const expected = [
            { sourceProject: 'test-a', file: 'tests/a/suite.test.ts', message: 'Circular dependency detected: test-b <-> test-a' },
            { sourceProject: 'test-b', file: 'tests/b/suite.test.ts', message: 'Circular dependency detected: test-a <-> test-b' },
        ];

        const violations = await layered({
            projects: {
                app: { root: 'products/apps/web', type: 'app', projectFiles: ['main.ts'] },
                'test-app': { root: 'tests/products/apps/web', projectFiles: ['app.test.ts'], depsItCreates: ['app'] },
                'test-a': { root: 'tests/a', projectFiles: ['suite.test.ts'], depsItCreates: ['test-b'] },
                'test-b': { root: 'tests/b', projectFiles: ['suite.test.ts'], depsItCreates: ['test-a'] },
            },
        });

        expect(new Set(violations)).toStrictEqual(new Set(expected));
    });

    it('enforces a nested layer deny rule and allows a sibling with the same prefix', async () => {
        const expected = [
            {
                sourceProject: 'panel',
                file: 'libs/client/ui/panel.ts',
                message: 'A project tagged with "layer:libs/client/ui" cannot depend on any projects with tags: "layer:libs/host/driver" (found "driver")',
            },
            {
                sourceProject: 'panel',
                file: 'libs/client/ui/panel.ts',
                message: 'A project tagged with "layer:libs/client/ui" can only depend on projects with tags: "layer:libs", "layer:libs/client/ui", "layer:libs/host/driver-bridge", "layer:libs/host/driver" (found "app")',
            },
        ];

        const violations = await reported(ruleModule, {
            layers: {
                libs: { dependsOn: ['libs'] },
                'libs/client/ui': { dependsOn: ['libs'], notDependsOn: ['libs/host/driver'] },
                'libs/host/driver-bridge': { dependsOn: ['libs'] },
                products: { dependsOn: ['libs'], scoped: true },
            },
        })({
            projects: {
                driver: { root: 'libs/host/driver/native', projectFiles: ['driver.ts'] },
                bridge: { root: 'libs/host/driver-bridge', projectFiles: ['bridge.ts'] },
                core: { root: 'libs/core', projectFiles: ['core.ts'], depsItCreates: ['driver', 'panel'] },
                panel: { root: 'libs/client/ui', projectFiles: ['panel.ts'], depsItCreates: ['bridge', 'driver', 'app'] },
                app: { root: 'products/apps/example', projectFiles: ['main.ts'], depsItCreates: ['bridge'] },
            },
        });

        expect(new Set(violations)).toStrictEqual(new Set(expected));
    });

    it('passes through depConstraints with sourceTag and allSourceTags and enforces empty dependsOn leaf layers', async () => {
        const expected = [
            { sourceProject: 'leaf', file: 'libs/leaf/entry.ts', message: 'A project tagged with "layer:libs/leaf" cannot depend on any projects with tags (found "core")' },
            { sourceProject: 'edge', file: 'libs/edge/entry.ts', message: 'A project tagged with release" and "docker cannot depend on any projects with tags: "experimental" (found "exp")' },
            { sourceProject: 'solo', file: 'libs/solo/entry.ts', message: 'A project tagged with "restricted" can only depend on projects with tags: "allowed" (found "core")' },
        ];

        const violations = await reported(ruleModule, {
            layers: {
                libs: { dependsOn: ['libs'] },
                'libs/leaf': { dependsOn: [] },
            },
            depConstraints: [
                { allSourceTags: ['release', 'docker'], notDependOnProjectsWithTags: ['experimental'] },
                { sourceTag: 'restricted', onlyDependOnProjectsWithTags: ['allowed'] },
            ],
        })({
            projects: {
                core: { root: 'libs/core', projectFiles: ['entry.ts'] },
                ok: { root: 'libs/ok', tags: ['allowed'], projectFiles: ['entry.ts'] },
                exp: { root: 'libs/exp', tags: ['experimental'], projectFiles: ['entry.ts'] },
                leaf: { root: 'libs/leaf', projectFiles: ['entry.ts'], depsItCreates: ['core'] },
                edge: { root: 'libs/edge', tags: ['release', 'docker'], projectFiles: ['entry.ts'], depsItCreates: ['exp', 'core'] },
                solo: { root: 'libs/solo', tags: ['restricted'], projectFiles: ['entry.ts'], depsItCreates: ['ok', 'core'] },
            },
        });

        expect(new Set(violations)).toStrictEqual(new Set(expected));
    });

    it('allows app dependencies only from layers opting in with allowApps when the target layer is permitted, while still blocking denied layers, non-opted layers, and cycles', async () => {
        const expected = [
            { sourceProject: 'lib-consumer', file: 'libs/consumer/entry.ts', message: 'A dependency on an app project is forbidden (found "lib-cli")' },
            { sourceProject: 'lib-test-bad', file: 'tests/libs/bad/suite.test.ts', message: 'A dependency on an app project is forbidden (found "web-app")' },
            {
                sourceProject: 'lib-test-bad',
                file: 'tests/libs/bad/suite.test.ts',
                message: 'A project tagged with "layer:tests/libs" can only depend on projects with tags: "layer:libs", "layer:tests/support" (found "web-app")',
            },
            { sourceProject: 'prod-test-denied', file: 'tests/products/denied/suite.test.ts', message: 'A dependency on an app project is forbidden (found "restricted-app")' },
            {
                sourceProject: 'prod-test-denied',
                file: 'tests/products/denied/suite.test.ts',
                message: 'A project tagged with "scope:tests/products/denied" cannot depend on any projects with tags: "layer:products/restricted" (found "restricted-app")',
            },
            { sourceProject: 'cycle-app', file: 'products/apps/cycle/main.ts', message: 'Circular dependency detected: cycle-test <-> cycle-app' },
            {
                sourceProject: 'cycle-app',
                file: 'products/apps/cycle/main.ts',
                message: 'A project tagged with "scope:products/apps/cycle" can only depend on projects with tags: "layer:libs", "scope:products/apps/cycle" (found "cycle-test")',
            },
            { sourceProject: 'cycle-test', file: 'tests/products/cycle/project.json', message: 'Circular dependency detected: cycle-app <-> cycle-test' },
        ];

        const options = {
            layers: {
                libs: { dependsOn: ['libs'] },
                products: { dependsOn: ['libs'], scoped: true },
                'tests/support': { dependsOn: ['libs', 'tests/support'] },
                'tests/libs': { dependsOn: ['libs', 'tests/support'], allowApps: true },
                'tests/products': { dependsOn: ['libs', 'products', 'tests/support'], notDependsOn: ['products/restricted'], scoped: true, allowApps: true },
            },
        };
        const { data, error } = await resolveRule({ rule: './tools/conformance/boundaries/rule.ts', options });
        assert(data !== null, String(error));

        const violations = await reported(
            data.ruleModule,
            options,
        )({
            projects: {
                'lib-cli': { root: 'libs/cli', type: 'app', projectFiles: ['main.ts'] },
                'lib-consumer': { root: 'libs/consumer', projectFiles: ['entry.ts'], depsItCreates: ['lib-cli'] },
                'lib-test-ok': { root: 'tests/libs/cli', projectFiles: ['cli.test.ts'], depsItCreates: ['lib-cli'] },
                'web-app': { root: 'products/apps/web', type: 'app', projectFiles: ['main.ts'] },
                'prod-test-ok': { root: 'tests/products/web', projectFiles: ['web.test.ts'], depsItCreates: ['web-app'] },
                'lib-test-bad': { root: 'tests/libs/bad', projectFiles: ['suite.test.ts'], depsItCreates: ['web-app'] },
                'restricted-app': { root: 'products/restricted/app', type: 'app', projectFiles: ['main.ts'] },
                'prod-test-denied': { root: 'tests/products/denied', projectFiles: ['suite.test.ts'], depsItCreates: ['restricted-app'] },
                'cycle-app': { root: 'products/apps/cycle', type: 'app', projectFiles: ['main.ts'], depsItCreates: ['cycle-test'] },
                'cycle-test': { root: 'tests/products/cycle', projectFiles: ['project.json', 'cycle.test.ts'], depsItCreates: ['cycle-app'] },
            },
        });

        expect(new Set(violations)).toStrictEqual(new Set(expected));
    });
});
