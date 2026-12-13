import { existsSync, globSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { vitestConfig } from '@rasm/testing/vitest';
import { Schema } from 'effect';
import { configDefaults, defaultExclude, defineConfig, type TestProjectInlineConfiguration } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ISOLATED = ['nx', '@nx/devkit'];
const LONG = ['testcontainers', '@testcontainers/postgresql', '@testcontainers/clickhouse', '@modelcontextprotocol/conformance', 'selenium-webdriver'];

// --- [MODELS] --------------------------------------------------------------------------

const Dependencies = Schema.Record(Schema.String, Schema.String);
const decodeManifest = Schema.decodeSync(
    Schema.fromJsonString(
        Schema.Struct({
            name: Schema.String,
            dependencies: Schema.optionalKey(Dependencies),
            devDependencies: Schema.optionalKey(Dependencies),
            peerDependencies: Schema.optionalKey(Dependencies),
            nx: Schema.optionalKey(Schema.Struct({ metadata: Schema.optionalKey(Schema.Struct({ vitestIsolate: Schema.optionalKey(Schema.Boolean), vitestLong: Schema.optionalKey(Schema.Boolean) })) })),
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

export default defineConfig({
    plugins: [vitestConfig.bounded],
    test: {
        ...vitestConfig.base,
        fsModuleCachePath: '.cache/vitest',
        forceRerunTriggers: [...configDefaults.forceRerunTriggers, '**/global-setup.ts'],
        projects: globSync('tests/**/package.json', { cwd: import.meta.dirname, exclude: ['**/node_modules/**', '**/.*/**'] }).flatMap((file): TestProjectInlineConfiguration[] => {
            const dir = dirname(file);
            const at = (name: string) => join(import.meta.dirname, dir, name);
            const { name, dependencies = {}, devDependencies = {}, peerDependencies = {}, nx } = decodeManifest(readFileSync(at('package.json'), 'utf-8'));
            const declares = (dependency: string) => dependency in dependencies || dependency in devDependencies;
            const nxDriven = ISOLATED.some(declares);
            const setup = existsSync(at('global-setup.ts'));
            const isolated = nxDriven || setup || nx?.metadata?.vitestIsolate === true;
            return existsSync(at('vitest.config.ts')) || !('vitest' in devDependencies) || 'vitest' in peerDependencies
                ? []
                : [
                      {
                          extends: true,
                          test: {
                              name,
                              dir,
                              exclude: [...defaultExclude, '**/*.spec.ts', '**/*.browser.test.ts', '**/*.workers.test.ts'],
                              pool: isolated ? 'forks' : 'threads',
                              isolate: isolated,
                              ...(nxDriven && { env: { NX_DAEMON: 'false', NX_WORKSPACE_DATA_DIRECTORY: '.nx/workspace-data' } }),
                              ...(setup && { globalSetup: [at('global-setup.ts')] }),
                              ...((LONG.some(declares) || setup || nx?.metadata?.vitestLong === true) && vitestConfig.long),
                          },
                      },
                  ];
        }),
    },
});
