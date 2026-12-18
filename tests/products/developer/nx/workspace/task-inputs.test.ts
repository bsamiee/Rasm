import plugin from '@rasm/nx-workspace';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = Workspace.it.extend('hash', ({ workspace }) => async (files: Readonly<Record<string, string>>, target: string) => {
    const graph = await workspace.write(files).graph(plugin);
    const { files: hashed } = await workspace.planned({ graph, project: 'repo', target });
    return hashed;
});

describe('check--conformance', () => {
    test.for([
        { plugins: [], hashed: ['apps/web/package.json', 'nx.json', 'package.json', 'rules/example/rule.ts', 'rules/package.json'] },
        { plugins: ['@acme/nx-rust'], hashed: ['apps/web/package.json', 'crate/Cargo.toml', 'nx.json', 'package.json', 'rules/example/rule.ts', 'rules/package.json'] },
    ])('hashes $hashed where the workspace registers $plugins', async ({ plugins, hashed }, { hash }) => {
        await expect(
            hash(
                {
                    'package.json': '{ "name": "repo", "private": true, "workspaces": ["rules", "apps/*"] }',
                    'nx.json': Formatter.formatJson({ plugins, conformance: { rules: [{ rule: './rules/example/rule.ts' }] } }),
                    'rules/package.json': '{ "name": "local-rules", "private": true }',
                    'rules/example/rule.ts': 'export default {};\n',
                    'apps/web/package.json': '{ "name": "web" }',
                    'apps/web/index.ts': 'export {};\n',
                    'crate/Cargo.toml': '[package]\nname = "crate"\n',
                },
                'check--conformance',
            ).then((files) => files.toSorted()),
        ).resolves.toStrictEqual(hashed);
    });
});

describe('test--ast-grep', () => {
    test('hashes the root ignore file, the config, every file of its rule, utility, and test folders, and each ignored parser it loads', async ({ hash }) => {
        const files = await hash(
            {
                'package.json': '{ "name": "repo", "private": true }',
                '.gitignore': '*.so\n',
                'sgconfig.yml': 'ruleDirs: [rules]\nutilDirs: [utils]\ntestConfigs:\n  - testDir: rule-tests\ncustomLanguages:\n  pkl:\n    libraryPath: parsers/pkl.so\n',
                'rules/no-any.yml': 'id: no-any\n',
                'utils/shared.yml': 'id: shared\n',
                'rule-tests/no-any-test.yml': 'id: no-any\n',
                'parsers/pkl.so': 'binary',
                'parsers/other.so': 'binary',
                'docs/notes.md': 'notes\n',
            },
            'test--ast-grep',
        );

        expect(files.toSorted()).toStrictEqual(['.gitignore', 'parsers/pkl.so', 'rule-tests/no-any-test.yml', 'rules/no-any.yml', 'sgconfig.yml', 'utils/shared.yml']);
    });
});
