import { existsSync, globSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { vitestConfig } from '@rasm/testing/vitest';
import { Schema } from 'effect';
import type { TestProjectInlineConfiguration } from 'vitest/config';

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

export default vitestConfig.base(import.meta.dirname, ({ root }) => ({
    test: {
        projects: globSync('tests/**/package.json', { cwd: root, exclude: ['**/node_modules/**', '**/.*/**'] }).flatMap((file): TestProjectInlineConfiguration[] => {
            const dir = dirname(file);
            const at = (name: string) => join(root, dir, name);
            const { name, dependencies = {}, devDependencies = {}, peerDependencies = {}, nx } = decodeManifest(readFileSync(at('package.json'), 'utf-8'));
            const declares = (dependency: string) => dependency in dependencies || dependency in devDependencies;
            const nxDriven = ISOLATED.some(declares);
            const setup = existsSync(at('global-setup.ts'));
            return existsSync(at('vitest.config.ts')) || !('vitest' in devDependencies) || 'vitest' in peerDependencies
                ? []
                : [
                      {
                          test: {
                              name,
                              dir,
                              ...(!(nxDriven || setup || nx?.metadata?.vitestIsolate === true) && { pool: 'threads', isolate: false }),
                              ...(nxDriven && { env: { NX_DAEMON: 'false', NX_WORKSPACE_DATA_DIRECTORY: '.cache/nx/vitest', NX_CACHE_DIRECTORY: '.cache/nx/vitest/cache' } }),
                              ...(setup && { globalSetup: [at('global-setup.ts')] }),
                              ...((LONG.some(declares) || setup || nx?.metadata?.vitestLong === true) && vitestConfig.long),
                          },
                      },
                  ];
        }),
    },
}));
