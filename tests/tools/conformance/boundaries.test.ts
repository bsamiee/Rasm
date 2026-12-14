import boundariesRule from '@rasm/conformance/boundaries/rule';
import { Array, Order } from 'effect';
import { describe, expect, it } from 'vitest';
import { Conformance } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const layered = Conformance.report(boundariesRule, {
    layers: {
        libs: { dependsOn: ['libs'] },
        products: { dependsOn: ['libs', 'products/shared'], scoped: true },
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('boundaries', () => {
    it('attributes a tag violation to the importing source when the layer allows app imports', async () => {
        const violations = await Conformance.report(boundariesRule, {
            layers: { tests: { dependsOn: ['products'], allowApps: true } },
            depConstraints: [{ sourceTag: 'isolated', notDependOnProjectsWithTags: ['private'] }],
        })({
            projects: {
                app: { root: 'products/client', type: 'app', tags: ['private'] },
                suite: { root: 'tests/client', tags: ['isolated'], projectFiles: ['suite.test.ts', 'package.json'], depsItCreates: ['app'] },
            },
        });

        expect(violations).toHaveLength(1);
        expect(violations[0]?.sourceProject).toBe('suite');
        expect(violations[0]?.file).toBe('tests/client/suite.test.ts');
        expect(violations[0]?.message).toContain('"isolated"');
    });

    it('includes the layer-root project in the same scope as its descendants', async () => {
        await expect(
            Conformance.report(boundariesRule, { layers: { products: { dependsOn: [], scoped: true } } })({
                projects: {
                    outer: { root: 'products', projectFiles: ['entry.ts'], depsItCreates: ['child'] },
                    child: { root: 'products/child', projectFiles: ['entry.ts'] },
                },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('does not apply a real layer’s constraints to unclassified projects', async () => {
        const violations = await Conformance.report(boundariesRule, { layers: { __unconstrained: { dependsOn: [] }, libs: { dependsOn: ['libs'] } } })({
            projects: {
                library: { root: 'libs/library' },
                unrelated: { root: 'docs/example', projectFiles: ['reader.ts'], depsItCreates: ['library'] },
                isolated: { root: '__unconstrained/plugin', projectFiles: ['plugin.ts'], depsItCreates: ['library'] },
            },
        });

        expect(violations).toHaveLength(1);
        expect(violations[0]?.sourceProject).toBe('isolated');
        expect(violations[0]?.file).toBe('__unconstrained/plugin/plugin.ts');
        expect(violations[0]?.message).toContain('layer:__unconstrained');
    });

    it('holds each dependency across all languages to the layers its deepest named folder lists using ephemeral in-memory tags', async () => {
        const violations = await layered({
            projects: {
                core: { root: 'libs/typescript/core', projectFiles: ['entry.ts'], depsItCreates: ['shared', 'app'] },
                shared: { root: 'libs/rust/shared', projectFiles: ['lib.rs'] },
                'dotnet-lib': { root: 'libs/dotnet/geom', projectFiles: ['Geom.cs'], depsItCreates: ['shared'] },
                'cpp-lib': { root: 'libs/cpp/math', projectFiles: ['math.cpp'], depsItCreates: ['shared'] },
                'py-lib': { root: 'libs/python/data', projectFiles: ['data.py'], depsItCreates: ['shared'] },
                'swift-lib': { root: 'libs/swift/kit', projectFiles: ['Kit.swift'], depsItCreates: ['shared'] },
                edge: { root: 'libs/edge', projectFiles: ['entry.ts'], depsItCreates: [['app', 'implicit']] },
                compiled: { root: 'libs/compiled', metadata: { compilerDependencies: ['products/analyzer'] }, depsItCreates: [['analyzer', 'implicit']] },
                analyzer: { root: 'products/analyzer' },
                app: { root: 'products/apps/app', projectFiles: ['entry.ts'], depsItCreates: ['shared', 'dotnet-lib', 'cpp-lib', 'py-lib', 'swift-lib'] },
                panel: { root: 'products/apps/app/panel', projectFiles: ['entry.ts'], depsItCreates: ['app', 'shared', 'kit'] },
                kit: { root: 'products/shared/kit', projectFiles: ['entry.ts'], depsItCreates: ['app'] },
                other: { root: 'products/apps/other', projectFiles: ['entry.ts'], depsItCreates: ['app'] },
                site: { root: 'docs/site', projectFiles: ['entry.ts'], depsItCreates: ['app'] },
            },
        });

        expect(violations.map(({ sourceProject, file }) => ({ sourceProject, file }))).toStrictEqual(
            expect.arrayContaining([
                { sourceProject: 'core', file: 'libs/typescript/core/entry.ts' },
                { sourceProject: 'edge', file: undefined },
                { sourceProject: 'other', file: 'products/apps/other/entry.ts' },
            ]),
        );
        expect(violations).toHaveLength(3);
    });

    it('preserves real tags to reject npm:public depending on npm:private while stripping spoofed layer:* and scope:* tags', async () => {
        const violations = await Conformance.report(boundariesRule, {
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

        expect(violations.flatMap(({ sourceProject }) => Array.fromNullishOr(sourceProject)).toSorted(Order.String)).toStrictEqual(['core', 'other', 'pub']);
    });

    it('detects circular dependencies in unconstrained projects while allowing test suites to import apps under test', async () => {
        const violations = await layered({
            projects: {
                app: { root: 'products/apps/web', type: 'app', projectFiles: ['main.ts'] },
                'test-app': { root: 'tests/products/apps/web', projectFiles: ['app.test.ts'], depsItCreates: ['app'] },
                'test-a': { root: 'tests/a', projectFiles: ['suite.test.ts'], depsItCreates: ['test-b'] },
                'test-b': { root: 'tests/b', projectFiles: ['suite.test.ts'], depsItCreates: ['test-a'] },
            },
        });

        expect(violations).toHaveLength(2);
        expect(violations.every(({ message }) => message.startsWith('Circular dependency detected:'))).toBe(true);
    });

    it('enforces a nested layer deny rule and allows a sibling with the same prefix', async () => {
        const violations = await Conformance.report(boundariesRule, {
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

        expect(violations).toHaveLength(2);
        expect(violations.every(({ sourceProject }) => sourceProject === 'panel')).toBe(true);
    });

    it('deduplicates structurally identical depConstraints instead of double-reporting violations', async () => {
        const violations = await Conformance.report(boundariesRule, {
            layers: { libs: { dependsOn: ['libs'] } },
            depConstraints: [
                { sourceTag: 'npm:public', notDependOnProjectsWithTags: ['npm:private'] },
                { sourceTag: 'restricted', onlyDependOnProjectsWithTags: ['allowed'] },
                { sourceTag: 'restricted', onlyDependOnProjectsWithTags: ['allowed'] },
            ],
        })({
            projects: {
                pub: { root: 'libs/pub', tags: ['npm:public'], projectFiles: ['entry.ts'], depsItCreates: ['priv'] },
                priv: { root: 'libs/priv', tags: ['npm:private'], projectFiles: ['entry.ts'] },
                solo: { root: 'libs/solo', tags: ['restricted'], projectFiles: ['entry.ts'], depsItCreates: ['priv'] },
            },
        });

        expect(violations).toHaveLength(2);
        expect(violations.flatMap(({ sourceProject }) => Array.fromNullishOr(sourceProject)).toSorted(Order.String)).toStrictEqual(['pub', 'solo']);
    });

    it('reports app imports once without double-reporting when allowApps layers violate layer constraints', async () => {
        const violations = await Conformance.report(boundariesRule, {
            layers: {
                libs: { dependsOn: ['libs'] },
                products: { dependsOn: ['libs'], scoped: true },
                'tests/support': { dependsOn: ['libs', 'tests/support'] },
                'tests/libs': { dependsOn: ['libs', 'tests/support'], allowApps: true },
                'tests/products': { dependsOn: ['libs', 'products', 'tests/support'], notDependsOn: ['products/restricted'], scoped: true, allowApps: true },
            },
        })({
            projects: {
                'lib-cli': { root: 'libs/cli', type: 'app', projectFiles: ['main.ts'] },
                'lib-consumer': { root: 'libs/consumer', projectFiles: ['entry.ts'], depsItCreates: ['lib-cli'] },
                'lib-test-ok': { root: 'tests/libs/cli', projectFiles: ['cli.test.ts'], depsItCreates: ['lib-cli'] },
                'web-app': { root: 'products/apps/web', type: 'app', projectFiles: ['main.ts'] },
                'prod-test-ok': { root: 'tests/products/web', projectFiles: ['web.test.ts'], depsItCreates: ['web-app'] },
                'lib-test-bad': { root: 'tests/libs/bad', projectFiles: ['suite.test.ts'], depsItCreates: ['web-app'] },
                'restricted-app': { root: 'products/restricted/app', type: 'app', projectFiles: ['main.ts'] },
                'prod-test-denied': { root: 'tests/products/denied', projectFiles: ['suite.test.ts'], depsItCreates: ['restricted-app'] },
            },
        });

        expect(violations).toHaveLength(3);
        expect(violations.flatMap(({ sourceProject }) => Array.fromNullishOr(sourceProject)).toSorted(Order.String)).toStrictEqual(['lib-consumer', 'lib-test-bad', 'prod-test-denied']);
        expect(violations.find(({ sourceProject }) => sourceProject === 'lib-consumer')?.message).toContain('app project is forbidden');
        expect(violations.find(({ sourceProject }) => sourceProject === 'lib-test-bad')?.message).toContain('layer:tests/libs');
        expect(violations.find(({ sourceProject }) => sourceProject === 'prod-test-denied')?.message).toContain('layer:products/restricted');
    });

    it('rejects metadata.compilerDependencies naming nonexistent project roots', async () => {
        const violations = await layered({
            projects: {
                compiled: { root: 'libs/compiled', metadata: { compilerDependencies: ['products/missing', 'products/analyzer'] } },
                analyzer: { root: 'products/analyzer' },
            },
        });

        expect(violations).toStrictEqual([{ sourceProject: 'compiled', message: 'metadata.compilerDependencies names nonexistent project root "products/missing"' }]);
    });
});
