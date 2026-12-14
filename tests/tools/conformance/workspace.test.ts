import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { resolveRule } from '@nx/conformance/resolve-rule';
import workspaceRule from '@rasm/conformance/workspace/rule';
import { Ajv } from 'ajv';
import { Array, Record, Schema } from 'effect';
import { describe, expect, it } from 'vitest';
import { Conformance } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALLOWED_TAGS = ['release', 'docker', 'npm:public', 'npm:private'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const checked = Conformance.report(workspaceRule, { allowedTags: ALLOWED_TAGS });
const checkedOnDisk = Conformance.onDisk(workspaceRule, { allowedTags: ALLOWED_TAGS });
const installed = (packages: Record.ReadonlyRecord<string, string>) => Record.mapEntries(packages, (version, key) => [`npm:${key}`, { type: 'npm' as const, name: `npm:${key}` as const, data: { packageName: key.replace(/@[^@/]+$/u, ''), version } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace', () => {
    it('reports schema errors in release configuration alongside tag violations', async () => {
        const violations = await checked({
            files: { 'nx.json': { release: null } },
            projects: { lib: { tags: ['unregistered'] } },
        });

        expect(violations).toHaveLength(2);
        expect(violations[0]?.file).toBe('nx.json');
        expect(violations[0]?.message).toMatch(/^nx\.json\/release /u);
        expect(violations[1]).toStrictEqual({ sourceProject: 'lib', message: 'carries unapproved tag unregistered, use an allowed tag or project metadata instead' });
    });

    it('validates executor and generator collection entries, implementation files, and JSON Schemas (Draft-07 and 2020-12)', async () => {
        const file = 'libs/plugin/executors.json';
        const violations = await checked({
            projects: { plugin: { tags: ['release'] } },
            files: {
                'nx.json': { release: { projects: ['tag:release'] } },
                'libs/plugin/package.json': { executors: './executors.json' },
                [file]: {
                    executors: {
                        invalid: { implementation: './run' },
                        missingImpl: { implementation: './dist/executors/missing/executor#run', schema: './schema-ok.json' },
                        badSchema: { implementation: './dist/executors/ok/executor#run', schema: './schema-bad.json' },
                        directory: { implementation: './dist/executors/ok/executor#run', schema: './directory.json' },
                        validDraft7: { implementation: './dist/executors/ok/executor#run', schema: './schema-ok.json' },
                        valid2020: { implementation: './dist/executors/ok/executor#run', schema: './schema-2020.json' },
                    },
                },
                'libs/plugin/executors/ok/executor.ts': '',
                'libs/plugin/directory.json/marker': '',
                'libs/plugin/schema-ok.json': { $schema: 'https://json-schema.org/draft-07/schema#', type: 'object', properties: {} },
                'libs/plugin/schema-2020.json': { $schema: 'https://json-schema.org/draft/2020-12/schema', type: 'object', properties: {} },
                'libs/plugin/schema-bad.json': { type: 'not-a-valid-json-schema-type' },
            },
        });

        expect(violations).toHaveLength(4);
        expect(violations.every(({ sourceProject }) => sourceProject === 'plugin')).toBe(true);
        expect(violations.every(({ file: violationFile }) => violationFile === file)).toBe(true);
        expect(violations[0]?.message).toMatch(/^entry "invalid" has invalid collection entry/u);
        expect(violations[1]?.message).toBe('entry "missingImpl" names missing implementation ./dist/executors/missing/executor#run');
        expect(violations[2]?.message).toMatch(/^entry "badSchema" has invalid JSON Schema at libs\/plugin\/schema-bad\.json/u);
        expect(violations[3]?.message).toBe('entry "directory" names missing schema libs/plugin/directory.json');
    });

    it('accepts valid settings, aligned nx migration group, allowlisted tags, valid metadata, existing plugin collections, and selected release projects', async () => {
        await expect(
            checked({
                files: {
                    'nx.json': { parallel: 4, release: { groups: { libraries: { projects: ['tag:release'] }, tools: { projects: 'cli' } } } },
                    'libs/lib/package.json': { name: '@test/lib', executors: './executors.json' },
                    'libs/lib/executors.json': { executors: { run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/schema.json' } } },
                    'libs/lib/executors/run/executor.ts': '',
                    'libs/lib/executors/run/schema.json': { type: 'object' },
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

    it('rejects tags outside ruleOptions.allowedTags and invalid project metadata', async () => {
        const violations = await Conformance.report(workspaceRule, { allowedTags: ['custom-tag'] })({
            files: { 'nx.json': { release: { projects: ['tag:custom-tag'] } } },
            projects: {
                lib: { tags: ['custom-tag', 'release'], metadata: { technologies: ['typescript'], host: 'rhino' } },
                app: { tags: ['technology:dotnet'], metadata: { platforms: ['macos'] } },
                dup: { metadata: { platforms: ['darwin', 'darwin'], technologies: ['swift', 'swift'] } },
                empty: { metadata: { technologies: [] } },
                blank: { metadata: { host: '' } },
            },
        });

        expect(violations).toHaveLength(6);
        expect(violations.filter(({ message }) => message.includes('unapproved tag'))).toHaveLength(2);
        expect(violations.filter(({ message }) => message.startsWith('states invalid metadata'))).toHaveLength(4);
    });

    it('reports nx.json schema errors, split nx migration-group versions, missing collections, and unselected release projects', async () => {
        const violations = await checked({
            files: {
                'nx.json': { parallel: 'many', release: { projects: ['tag:release'] } },
                'libs/bad/package.json': { name: '@test/bad', executors: './executors.json', generators: './generators.json' },
                'libs/bad/executors.json': { executors: { alias: './dist/executors/alias/executor#execute', run: { implementation: './dist/executors/run/executor#execute', schema: './executors/run/missing.json' } } },
                'libs/bad/executors/run/executor.ts': '',
                'libs/corrupt/package.json': { name: '@test/corrupt', executors: './executors.json' },
                'libs/corrupt/executors.json': '{ invalid json',
            },
            externalNodes: installed({ nx: '24.2.0', '@nx/devkit': '24.2.0', '@nx/devkit@24.0.6': '24.0.6', 'create-nx-workspace': '23.0.0', '@nx/key': '5.0.0' }),
            projects: { lib: { tags: ['release'] }, bad: {}, corrupt: {}, app: { release: { version: {} } } },
        });

        expect(violations).toHaveLength(6);
        expect(violations.some(({ workspaceViolation }) => workspaceViolation === true)).toBe(true);
        expect(violations.some(({ sourceProject }) => sourceProject === 'app')).toBe(true);
    });

    it('reports release configuration errors when release matches no projects', async () => {
        const violations = await checked({ files: { 'nx.json': { release: {} } }, projects: { lib: { release: {} }, app: {} } });

        expect(violations).toHaveLength(1);
        expect(violations[0]?.file).toBe('nx.json');
        expect(violations[0]?.message).toMatch(/^release RELEASE_GROUP_MATCHES_NO_PROJECTS/u);
    });

    it('reports git-tracked files matched by .gitignore without flagging regular tracked files or git submodules', async () => {
        const violations = await checkedOnDisk({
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

    it('rejects expanded machine-specific runtime inputs in nx.json while accepting portable runtime commands', async () => {
        const violations = await checked({
            files: {
                'nx.json': {
                    namedInputs: {
                        xcode: [{ runtime: 'sw_vers -buildVersion' }, { runtime: 'xcodebuild -version' }, { runtime: 'uname -sm' }, { runtime: 'uname -n' }],
                    },
                    targetDefaults: {
                        build: { inputs: [{ runtime: '/nix/store/abc-tool/bin/tool --version' }, { runtime: 'hostname' }, { runtime: 'whoami' }, { runtime: 'id -un' }, { runtime: '/opt/homebrew/bin/tool' }, { runtime: '/Users/dev/bin/tool' }] },
                    },
                },
            },
            projects: {},
        });

        expect(violations).toHaveLength(8);
        expect(violations.every(({ file }) => file === 'nx.json')).toBe(true);
    });

    it('validates all conformance rule JSON Schemas directly with Ajv and rejects invalid ruleOptions', () => {
        const ajv = new Ajv({ strict: false, allErrors: true });
        const decodeSchema = Schema.decodeSync(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)));
        const invalidCases: readonly (readonly [rule: string, options: unknown])[] = [
            ['workspace', {}],
            ['workspace', { allowedTags: ['release'], strict: true }],
            ['typescript', { unknown: true }],
            ['targets', { unknown: true }],
            ['tasks', { unknown: true }],
            ['tests-layout', { support: { folder: 'tests/support', roots: [] } }],
            ['boundaries', {}],
            ['boundaries', { layers: {}, depConstraints: [{}] }],
            ['boundaries', { layers: {}, depConstraints: [{ sourceTag: 'a', allSourceTags: ['b'] }] }],
        ];
        const validators = new Map(Array.dedupe(invalidCases.map(([rule]) => rule)).map((rule) => [rule, ajv.compile(decodeSchema(readFileSync(resolve('tools/conformance', rule, 'schema.json'), 'utf-8')))] as const));
        const results = invalidCases.map(([rule, options]) => ({ rule, valid: validators.get(rule)?.(options) === true }));

        expect(results.every(({ valid }) => !valid)).toBe(true);
    });

    it('resolves a conformance rule end-to-end through @nx/conformance resolveRule', async () => {
        const loaded = await resolveRule({ rule: './tools/conformance/targets/rule.ts' });

        expect(loaded.error).toBeNull();
        expect(loaded.data?.ruleModule.name).toBe('targets');
    });
});
