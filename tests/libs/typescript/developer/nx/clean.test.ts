import { chmodSync, existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { clean } from '@rasm/nx/executors/clean/executor';
import { refused } from '@rasm/testing-nx/refused';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter } from 'effect';
import { describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

const lib = {
    '.gitignore': 'packed\nbuilt.txt\n.artifacts\ncleaned.txt\n',
    'tools/record.mjs': "import { writeFileSync } from 'node:fs';\n\nconst [file, ...argv] = process.argv.slice(2);\nwriteFileSync(file, argv.join('\\n'));\n",
    'lib/index.js': 'export const lib = 1;\n',
    'lib/packed/lib.tgz': 'archive',
    'lib/staged/built.txt': 'built',
    'lib/staged/tracked.txt': 'source',
    '.artifacts/distribution/lib/lib.zip': 'archive',
    '.artifacts/release/lib/lib.zip': 'archive',
    'lib/project.json': Formatter.formatJson({
        name: 'lib',
        targets: {
            pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed/lib.tgz'] },
            stage: { executor: 'nx:noop', outputs: ['{projectRoot}/staged', '{projectRoot}/index.js'] },
            archive: { executor: 'nx:noop', outputs: ['{options.outputPath}'], options: { outputPath: '.artifacts/distribution/lib' }, configurations: { release: { outputPath: '.artifacts/release/lib' } } },
        },
    }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('clean executor', () => {
    it('removes each declared output of every project target and keeps each file the workspace tracks', async ({ workspace }) => {
        workspace.write(lib).committed();
        const graph = await workspace.graph({});

        await clean({}, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect(['lib/packed/lib.tgz', 'lib/staged/built.txt', 'lib/staged/tracked.txt', 'lib/index.js'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual(['lib/staged/tracked.txt', 'lib/index.js']);
    });

    it('keeps each file a negated output excludes from a declared output', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...lib,
                'lib/packed/lib.tgz.sig': 'signature',
                'lib/project.json': Formatter.formatJson({ name: 'lib', targets: { sign: { executor: 'nx:noop', outputs: ['{projectRoot}/packed', '!{projectRoot}/packed/lib.tgz'] } } }),
            })
            .graph({});

        await clean({}, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect(['lib/packed/lib.tgz', 'lib/packed/lib.tgz.sig'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual(['lib/packed/lib.tgz']);
    });

    it('removes each folder under the project root a removal left empty', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...lib,
                'lib/project.json': Formatter.formatJson({ name: 'lib', targets: { pack: { executor: 'nx:noop', outputs: ['{projectRoot}/packed/lib.tgz'] } } }),
            })
            .graph({});

        await clean({}, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect(['lib/packed', 'lib'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual(['lib']);
    });

    it('removes a folder under the project root a removal left empty whose name starts with two dots', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...lib,
                '.gitignore': `${lib['.gitignore']}..cache\n`,
                'lib/..cache/out/built.txt': 'built',
                'lib/project.json': Formatter.formatJson({ name: 'lib', targets: { cache: { executor: 'nx:noop', outputs: ['{projectRoot}/..cache/out'] } } }),
            })
            .graph({});

        await clean({}, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect(['lib/..cache/out', 'lib/..cache', 'lib'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual(['lib']);
    });

    it('removes the outputs of every configuration of a target', async ({ workspace }) => {
        const graph = await workspace.write(lib).graph({});

        await clean({}, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect(['.artifacts/distribution/lib', '.artifacts/release/lib', '.artifacts'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual(['.artifacts']);
    });

    it('ignores targets declaring no outputs without invoking legacy fallback guesses', async ({ workspace }) => {
        const graph = await workspace
            .write({
                '.gitignore': 'dist\n',
                'dist/lib/kept.txt': 'keep',
                'lib/project.json': Formatter.formatJson({ name: 'lib', targets: { build: { executor: 'nx:noop' } } }),
            })
            .graph({});

        await clean({}, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect(existsSync(join(workspace.root, 'dist/lib/kept.txt'))).toBe(true);
    });

    it('removes each file an extglob output matches and keeps the other files of its folder', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...lib,
                '.gitignore': `${lib['.gitignore']}out\n`,
                'lib/out/a.txt': 'a',
                'lib/out/b.txt': 'b',
                'lib/out/c.txt': 'c',
                'lib/project.json': Formatter.formatJson({ name: 'lib', targets: { emit: { executor: 'nx:noop', outputs: ['{projectRoot}/out/@(a|b).txt'] } } }),
            })
            .graph({});

        await clean({}, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect(['lib/out/a.txt', 'lib/out/b.txt', 'lib/out/c.txt'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual(['lib/out/c.txt']);
    });

    it('attempts every removal and fails naming each removal that failed', async ({ workspace }) => {
        const graph = await workspace.write(lib).graph({});
        const packed = join(workspace.root, 'lib/packed');
        chmodSync(packed, 0o500);

        const cleaned = clean({}, workspace.context({ graph, project: 'lib', target: 'clean' })).finally(() => {
            chmodSync(packed, 0o755);
        });

        await expect(cleaned).rejects.toSatisfy(refused(/^.*lib\/packed\/lib\.tgz.*$/u));
        expect(['lib/packed/lib.tgz', 'lib/staged/built.txt'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual(['lib/packed/lib.tgz']);
    });

    it('keeps the Nx data of the executor workspace until the post-task reset', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'lib/project.json': Formatter.formatJson({ name: 'lib' }),
                'nested/cache/nx/workspace-data/project-graph.json': '{}',
                'nested/cache/tool/dump.txt': 'temporary',
            })
            .graph({});
        const root = join(workspace.root, 'nested');
        vi.stubEnv('NX_WORKSPACE_DATA_DIRECTORY', 'cache/nx/workspace-data');
        vi.stubEnv('CLEAN_FIXTURE_CACHE', join(root, 'cache'));

        await clean({ folders: [{ variable: 'CLEAN_FIXTURE_CACHE' }] }, { ...workspace.context({ graph, project: 'lib', target: 'clean' }), root });

        expect(['cache/nx/workspace-data/project-graph.json', 'cache/tool/dump.txt'].filter((file) => existsSync(join(root, file)))).toStrictEqual(['cache/nx/workspace-data/project-graph.json']);
    });

    it('removes each match of a workspace pattern, and keeps a same-named folder outside the pattern and each file the workspace tracks under a match', async ({ workspace }) => {
        const scattered = { 'lib/pkg/__pycache__/a.pyc': '', 'lib/pkg/deep/__pycache__/b.pyc': '', 'other/__pycache__/c.pyc': '', 'lib/kept/__pycache__/d.pyc': '', 'lib/kept/__pycache__/tracked.py': 'source' };
        workspace.write({ '.gitignore': '*.pyc\n', 'lib/project.json': Formatter.formatJson({ name: 'lib' }), ...scattered }).committed();
        const graph = await workspace.graph({});

        await clean({ patterns: ['lib/**/__pycache__'] }, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect(['lib/pkg/__pycache__', 'lib/pkg/deep/__pycache__', 'other/__pycache__', 'lib/kept/__pycache__/d.pyc', 'lib/kept/__pycache__/tracked.py'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual(['other/__pycache__', 'lib/kept/__pycache__/tracked.py']);
    });

    it("runs the tool's own clean commands in default or per-command cwd, with the words after -- appended to each", async ({ workspace }) => {
        const graph = await workspace.write({ ...lib, 'other/keep.txt': '' }).graph({});

        await clean(
            {
                commands: [[execPath, join(workspace.root, 'tools/record.mjs'), 'cleaned.txt', 'swept'], { command: [execPath, join(workspace.root, 'tools/record.mjs'), 'nested.txt', 'scoped'], cwd: 'other' }],
                cwd: 'lib',
                __unparsed__: ['--verbose', 'all'],
            },
            workspace.context({ graph, project: 'lib', target: 'clean' }),
        );

        expect([readFileSync(join(workspace.root, 'lib/cleaned.txt'), 'utf-8'), readFileSync(join(workspace.root, 'other/nested.txt'), 'utf-8')]).toStrictEqual(['swept\n--verbose\nall', 'scoped\n--verbose\nall']);
    });

    it('runs cacheCommands, cacheFolders, and cachePatterns only when cache is true', async ({ workspace }) => {
        const graph = await workspace
            .write({
                '.gitignore': 'cached.txt\n*.tmp\n',
                'tools/record.mjs': lib['tools/record.mjs'],
                'lib/project.json': Formatter.formatJson({ name: 'lib' }),
                'lib/a.tmp': 'temp',
                'ext-cache/drivers/entry.bin': 'data',
                'ext-cache/other.bin': 'kept',
            })
            .graph({});
        vi.stubEnv('CLEAN_CACHE_DIR', join(workspace.root, 'ext-cache'));
        const cacheOptions = {
            cacheCommands: [[execPath, join(workspace.root, 'tools/record.mjs'), 'cached.txt', 'purged']],
            cacheFolders: [{ variable: 'CLEAN_CACHE_DIR', directory: 'drivers' }],
            cachePatterns: ['lib/*.tmp'],
        };

        await clean({ ...cacheOptions, cache: false }, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect([existsSync(join(workspace.root, 'cached.txt')), existsSync(join(workspace.root, 'lib/a.tmp')), existsSync(join(workspace.root, 'ext-cache/drivers/entry.bin'))]).toStrictEqual([false, true, true]);

        await clean({ ...cacheOptions, cache: true }, workspace.context({ graph, project: 'lib', target: 'clean' }));

        expect([readFileSync(join(workspace.root, 'cached.txt'), 'utf-8'), existsSync(join(workspace.root, 'lib/a.tmp')), existsSync(join(workspace.root, 'ext-cache/drivers/entry.bin'))]).toStrictEqual(['purged', false, false]);
        expect(readFileSync(join(workspace.root, 'ext-cache/other.bin'), 'utf-8')).toBe('kept');
    });

    it("stops at the first of the tool's own clean commands that fails, before any removal", async ({ workspace }) => {
        const graph = await workspace.write(lib).graph({});

        const cleaned = clean(
            {
                commands: [
                    [execPath, '-e', 'process.exit(1)'],
                    [execPath, join(workspace.root, 'tools/record.mjs'), 'cleaned.txt', 'swept'],
                ],
                cwd: 'lib',
            },
            workspace.context({ graph, project: 'lib', target: 'clean' }),
        );

        await expect(cleaned).rejects.toSatisfy(refused(/ exited 1$/u));
        expect(['lib/cleaned.txt', 'lib/packed/lib.tgz'].filter((file) => existsSync(join(workspace.root, file)))).toStrictEqual(['lib/packed/lib.tgz']);
    });
});
