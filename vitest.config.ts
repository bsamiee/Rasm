import { existsSync, globSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { vitestConfig } from '@rasm/testing/vitest';
import { defaultExclude, defaultInclude, defineConfig, type TestProjectInlineConfiguration } from 'vitest/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ISOLATED = ['nx', '@nx/devkit'] as const;
const LONG = ['testcontainers', '@testcontainers/postgresql', '@testcontainers/clickhouse', '@modelcontextprotocol/conformance', 'selenium-webdriver'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRecord = (value: unknown): value is Readonly<Record<string, unknown>> => typeof value === 'object' && value !== null && !Array.isArray(value);

const field = (record: Readonly<Record<string, unknown>>, key: string): Readonly<Record<string, unknown>> => {
    const held = record[key];
    return isRecord(held) ? held : {};
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const projects = await Promise.all(
    globSync('tests/**/package.json', { cwd: import.meta.dirname, exclude: ['**/node_modules/**', '**/.*/**'] }).map((file): Promise<readonly TestProjectInlineConfiguration[]> => {
        const root = dirname(file);
        const cwd = join(import.meta.dirname, root);
        return import(pathToFileURL(join(cwd, 'package.json')).href, { with: { type: 'json' } }).then((loaded: unknown) => {
            const manifest = field(isRecord(loaded) ? loaded : {}, 'default');
            const name = typeof manifest['name'] === 'string' ? manifest['name'] : root;
            const dependencies = field(manifest, 'dependencies');
            const devDependencies = field(manifest, 'devDependencies');
            const peerDependencies = field(manifest, 'peerDependencies');
            const metadata = field(field(manifest, 'nx'), 'metadata');
            const globalSetup = join(cwd, 'global-setup.ts');
            const hasGlobalSetup = existsSync(globalSetup);
            const hasDep = (dep: string) => dep in dependencies || dep in devDependencies;
            const isolated = ISOLATED.some(hasDep) || hasGlobalSetup || metadata['vitestIsolate'] === true;
            const long = LONG.some(hasDep) || hasGlobalSetup || metadata['vitestLong'] === true;
            return existsSync(join(cwd, 'vitest.config.ts')) || !('vitest' in devDependencies) || 'vitest' in peerDependencies
                ? []
                : [
                      {
                          test: {
                              name,
                              dir: import.meta.dirname,
                              include: defaultInclude.map((pattern) => `${root}/${pattern}`),
                              env: { CI: 'false', ...(('nx' in devDependencies || '@nx/devkit' in devDependencies) && { NX_DAEMON: 'false', NX_WORKSPACE_DATA_DIRECTORY: '.nx/workspace-data' }) },
                              exclude: [...defaultExclude, '**/*.spec.ts', '**/*.browser.test.ts', '**/*.workers.test.ts'],
                              ...(hasGlobalSetup && { globalSetup: [globalSetup] }),
                              ...(long && vitestConfig.long),
                              pool: isolated ? 'forks' : 'threads',
                              isolate: isolated,
                          },
                      },
                  ];
        });
    }),
);

export default defineConfig({
    plugins: [vitestConfig.bounded],
    test: {
        ...vitestConfig.base,
        fsModuleCachePath: '.cache/vitest',
        forceRerunTriggers: ['**/global-setup.ts'],
        projects: projects.flat(),
    },
});
