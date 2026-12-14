import { execFileSync } from 'node:child_process';
import { resolveRule } from '@nx/conformance/resolve-rule';
import { Record } from 'effect';
import { assert, describe, expect, it } from 'vitest';
import { reported } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const matching = (pattern: RegExp): unknown => expect.stringMatching(pattern);

const loaded = await resolveRule({ rule: './tools/conformance/workspace/rule.ts' });
assert(loaded.data !== null, String(loaded.error));
const { ruleModule } = loaded.data;
const checked = reported(ruleModule, undefined);

const installed = (packages: Record.ReadonlyRecord<string, string>) => Record.mapEntries(packages, (version, key) => [`npm:${key}`, { type: 'npm' as const, name: `npm:${key}` as const, data: { packageName: key.replace(/@[^@/]+$/u, ''), version } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace', () => {
    it('reports schema errors in release configuration alongside other findings', async () => {
        await expect(
            checked({
                files: { 'nx.json': { release: null } },
                projects: { lib: { tags: ['unregistered'] } },
            }),
        ).resolves.toStrictEqual([
            { file: 'nx.json', message: matching(/^nx\.json\/release /u) },
            { sourceProject: 'lib', message: 'carries unapproved tag unregistered, use an allowed tag or project metadata instead' },
        ]);
    });

    it('reports an invalid collection entry and a directory in place of an executor schema', async () => {
        const file = 'libs/plugin/executors.json';
        const violations = await checked({
            projects: { plugin: { tags: ['release'] } },
            files: {
                'nx.json': { release: { projects: ['tag:release'] } },
                'libs/plugin/package.json': { executors: './executors.json' },
                [file]: {
                    executors: {
                        invalid: { implementation: './run' },
                        directory: { implementation: './run', schema: './directory.json' },
                        valid: { implementation: './run', schema: './schema.json' },
                    },
                },
                'libs/plugin/directory.json/marker': '',
                'libs/plugin/schema.json': {},
            },
        });

        expect(violations).toStrictEqual([
            { sourceProject: 'plugin', file, message: matching(/^entry "invalid" has invalid options/u) },
            { sourceProject: 'plugin', file, message: 'entry "directory" names missing schema libs/plugin/directory.json' },
        ]);
    });

    it('accepts valid settings, aligned nx migration group, allowlisted tags, valid metadata, existing plugin collections, and selected release projects', async () => {
        await expect(
            checked({
                files: {
                    'nx.json': { parallel: 4, release: { groups: { libraries: { projects: ['tag:release'] }, tools: { projects: 'cli' } } } },
                    'libs/lib/package.json': { name: '@test/lib', executors: './executors.json' },
                    'libs/lib/executors.json': { executors: { run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/schema.json' } } },
                    'libs/lib/executors/run/schema.json': {},
                },
                externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/conformance': '24.2.0', '@nx/key': '5.0.0', 'nx-cloud': '19.1.0', effect: '4.2.0' }),
                projects: {
                    lib: { tags: ['release', 'npm:public'], metadata: { technologies: ['typescript'] } },
                    cli: { tags: ['npm:private'], release: { version: {} } },
                    app: { tags: ['docker'], metadata: { platforms: ['darwin'], host: 'rhino' }, release: {} },
                },
            }),
        ).resolves.toStrictEqual([]);
    });

    it('rejects any tag outside the allowlist and invalid project metadata', async () => {
        const expected = [
            { sourceProject: 'app', message: 'carries unapproved tag technology:dotnet, use an allowed tag or project metadata instead' },
            { sourceProject: 'app', message: 'carries unapproved tag lang:rust, use an allowed tag or project metadata instead' },
            { sourceProject: 'app', message: 'carries unapproved tag scope:custom, use an allowed tag or project metadata instead' },
            { sourceProject: 'app', message: 'states invalid metadata, Expected "darwin" | "linux" | "win32"\n  at ["platforms"][0]' },
            { sourceProject: 'dup', message: 'states invalid metadata, Expected an array with unique items\n  at ["platforms"]\nExpected an array with unique items\n  at ["technologies"]' },
            { sourceProject: 'empty', message: 'states invalid metadata, Missing key\n  at ["technologies"][0]' },
            { sourceProject: 'blank', message: 'states invalid metadata, Expected a value with a length of at least 1\n  at ["host"]' },
        ];

        const violations = await checked({
            files: { 'nx.json': { release: { projects: ['tag:release'] } } },
            projects: {
                lib: { tags: ['release'], metadata: { technologies: ['typescript'], host: 'rhino' } },
                app: { tags: ['technology:dotnet', 'lang:rust', 'scope:custom'], metadata: { platforms: ['macos'] } },
                dup: { metadata: { platforms: ['darwin', 'darwin'], technologies: ['swift', 'swift'] } },
                empty: { metadata: { technologies: [] } },
                blank: { metadata: { host: '' } },
            },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('honors custom allowedTags ruleOptions over defaults', async () => {
        const expected = [{ sourceProject: 'lib', message: 'carries unapproved tag release, use an allowed tag or project metadata instead' }];

        const violations = await reported(ruleModule, { allowedTags: ['custom-tag'] })({
            files: { 'nx.json': { release: { projects: ['tag:custom-tag'] } } },
            projects: { lib: { tags: ['custom-tag', 'release'] } },
        });

        expect(violations).toStrictEqual(expected);
    });

    it('reports nx.json schema errors, split migration-group versions, missing plugin collections or schemas, and invalid or unselected release config', async () => {
        const expected = [
            { file: 'nx.json', message: matching(/^nx\.json\/parallel /u) },
            { workspaceViolation: true, message: 'Installs nx and its migration group at 24.2.0 (nx, @nx/devkit); 24.0.6 (@nx/devkit); 23.0.0 (create-nx-workspace), move each to one version' },
            { sourceProject: 'bad', file: 'libs/bad/generators.json', message: 'generators names a missing collection' },
            { sourceProject: 'bad', file: 'libs/bad/executors.json', message: 'entry "run" names missing schema libs/bad/executors/run/missing.json' },
            { sourceProject: 'corrupt', file: 'libs/corrupt/executors.json', message: matching(/^executors collection does not parse,/u) },
            { sourceProject: 'app', message: 'holds release configuration outside nx.json release projects, select the project or drop it' },
        ];

        const violations = await checked({
            files: {
                'nx.json': { parallel: 'many', release: { projects: ['tag:release'] } },
                'libs/bad/package.json': { name: '@test/bad', executors: './executors.json', generators: './generators.json' },
                'libs/bad/executors.json': { executors: { alias: './dist/executors/alias/executor#execute', run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/missing.json' } } },
                'libs/corrupt/package.json': { name: '@test/corrupt', executors: './executors.json' },
                'libs/corrupt/executors.json': '{ invalid json',
            },
            externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/devkit@24.0.6': '24.0.6', 'create-nx-workspace': '23.0.0', '@nx/key': '5.0.0' }),
            projects: { lib: { tags: ['release'] }, bad: {}, corrupt: {}, app: { release: { version: {} } } },
        });

        expect(violations).toStrictEqual(expect.arrayContaining(expected));
        expect(violations).toHaveLength(expected.length);
    });

    it('reports release configuration errors when release matches no projects', async () => {
        await expect(checked({ files: { 'nx.json': { release: {} } }, projects: { lib: { release: {} }, app: {} } })).resolves.toStrictEqual([{ file: 'nx.json', message: matching(/^release RELEASE_GROUP_MATCHES_NO_PROJECTS/u) }]);
    });

    it('reports git-tracked files matched by .gitignore without flagging regular tracked files or git submodules', async () => {
        const violations = await checked({
            files: {
                'nx.json': { release: { projects: ['tag:release'] } },
                '.gitignore': 'ignored/\n',
                'ignored/leaked.txt': 'cached\n',
                'libs/lib/entry.ts': 'export const value = 1;\n',
            },
            projects: { lib: { tags: ['release'], projectFiles: ['entry.ts'] } },
            setup: (root) => {
                execFileSync('git', ['init', '-q'], { cwd: root });
                execFileSync('git', ['add', '.gitignore', 'libs/lib/entry.ts'], { cwd: root });
                execFileSync('git', ['add', '-f', 'ignored/leaked.txt'], { cwd: root });
                execFileSync('git', ['update-index', '--add', '--cacheinfo', '160000,1111111111111111111111111111111111111111,ignored/sub'], { cwd: root });
            },
        });

        expect(violations).toStrictEqual([{ file: 'ignored/leaked.txt', message: 'is tracked by git while matched by .gitignore, untrack it or refine .gitignore so Nx hashes it consistently' }]);
    });

    it('rejects machine-specific sw_vers and /nix/store/ runtime inputs in nx.json', async () => {
        const expected = [
            { file: 'nx.json', message: 'namedInputs.xcode.0 uses machine-specific runtime input "sw_vers -buildVersion", drop sw_vers or /nix/store/ references' },
            { file: 'nx.json', message: 'targetDefaults.build.inputs.0 uses machine-specific runtime input "/nix/store/abc-tool/bin/tool --version", drop sw_vers or /nix/store/ references' },
        ];

        const violations = await checked({
            files: {
                'nx.json': {
                    namedInputs: { xcode: [{ runtime: 'sw_vers -buildVersion' }, { runtime: 'xcodebuild -version' }] },
                    targetDefaults: { build: { inputs: [{ runtime: '/nix/store/abc-tool/bin/tool --version' }] } },
                },
            },
            projects: {},
        });

        expect(violations).toStrictEqual(expected);
    });

    it('rejects invalid ruleOptions against the schema of each rule', async () => {
        const invalidSpecs = [
            { rule: './tools/conformance/workspace/rule.ts', options: { strict: true } },
            { rule: './tools/conformance/typescript/rule.ts', options: { unknown: true } },
            { rule: './tools/conformance/targets/rule.ts', options: { unknown: true } },
            { rule: './tools/conformance/tasks/rule.ts', options: { unknown: true } },
            { rule: './tools/conformance/boundaries/rule.ts', options: {} },
            { rule: './tools/conformance/boundaries/rule.ts', options: { layers: {}, depConstraints: [{}] } },
            { rule: './tools/conformance/boundaries/rule.ts', options: { layers: {}, depConstraints: [{ sourceTag: 'a', allSourceTags: ['b'] }] } },
        ] as const;

        const rejected = await Promise.all(invalidSpecs.map((spec) => resolveRule(spec)));

        expect(rejected.map(({ error }) => error?.message)).toStrictEqual(invalidSpecs.map(({ rule }) => matching(new RegExp(`^${RegExp.escape(`The options given to rule "${rule}" could not be validated against its schema.`)}\\n`, 'u'))));
    });
});
