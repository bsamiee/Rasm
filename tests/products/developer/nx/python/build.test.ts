import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import python from '@rasm/nx-python';
import type { Workspace } from '@rasm/testing/workspace';
import { Array, Effect } from 'effect';
import { describe, expect } from 'vitest';
import { BUILT, it } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MEMBER = {
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*", "!{projectRoot}/README.md"] } }',
    'pyproject.toml': '[tool.uv.workspace]\nmembers = ["proj/*"]\n',
    'proj/my-lib/pyproject.toml': `[project]\nname = "my-lib"\nversion = "0.1.0"\nrequires-python = ">=3.13"\nreadme = "README.md"\n${BUILT}`,
    'proj/my-lib/README.md': '# my-lib\n',
    'proj/my-lib/src/my_lib/__init__.py': 'def one() -> int:\n    return 1\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const appended = (workspace: Workspace, file: string) => Effect.promise(async () => workspace.hashed({ graph: await workspace.write({ [file]: `${readFileSync(join(workspace.root, file), 'utf-8')}\n` }).graph(python), project: 'my-lib', target: 'build' }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('python build', () => {
    it.for([
        { case: 'no plugin options', options: undefined, folder: 'dist/' },
        { case: 'outputPath', options: { outputPath: '.artifacts/uv/{projectName}' }, folder: '.artifacts/uv/my-lib/' },
    ])('writes the sdist and wheel of a member only to the outputs it declares, with $case', async ({ options, folder }, { workspace }) => {
        execFileSync(...workspace.write(MEMBER).spawned('uv', ['lock', '--offline', '--quiet']));
        const graph = await workspace.graph(python, options);
        const before = workspace.files('tmp');

        const result = await workspace.run({ graph, project: 'my-lib', target: 'build' });

        const written = workspace.files('tmp').difference(before);

        expect(result.success).toBe(true);
        expect(
            [...written]
                .filter((file) => file.endsWith('.tar.gz') || file.endsWith('.whl'))
                .map((file) => file.replace(folder, ''))
                .toSorted(),
        ).toStrictEqual(['my_lib-0.1.0-py3-none-any.whl', 'my_lib-0.1.0.tar.gz']);
        expect([...written.difference(workspace.cached({ graph, project: 'my-lib', target: 'build' }))]).toStrictEqual([]);
    });

    it('changes the build hash of a member after an edit to each source file uv packs into its sdist', async ({ workspace }) => {
        execFileSync(...workspace.write(MEMBER).spawned('uv', ['lock', '--offline', '--quiet']));
        const graph = await workspace.graph(python);
        const sources = workspace.files();
        await workspace.run({ graph, project: 'my-lib', target: 'build' });
        const packed = execFileSync(...workspace.spawned('tar', ['-tzf', join(workspace.root, 'dist/my_lib-0.1.0.tar.gz')], { encoding: 'utf-8' }))
            .split('\n')
            .map((entry) => entry.replace('my_lib-0.1.0/', 'proj/my-lib/'))
            .filter((file) => sources.has(file))
            .toSorted();
        const built = await workspace.hashed({ graph, project: 'my-lib', target: 'build' });

        const edited = await Effect.runPromise(Effect.forEach(packed, (file) => appended(workspace, file)));

        expect(packed).toStrictEqual(['proj/my-lib/README.md', 'proj/my-lib/pyproject.toml', 'proj/my-lib/src/my_lib/__init__.py']);
        expect(Array.window([built, ...edited], 2).map(([before, after]) => before !== after)).toStrictEqual([true, true, true]);
    });
});
