import { chmod, copyFile, readdir, readFile, rm, stat, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { arch, execPath, platform, version } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { emitFiles } from '@rasm/vite/emit-files';
import { singleExecutable } from '@rasm/vite/single-executable';
import { Effect, Glob, Schema, Stream } from 'effect';
import { Zip } from 'effect/encoding';
import { assert, expect, vi } from 'vitest';
import { test } from '#/project';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeApi = Schema.decodeUnknownSync(Schema.Struct({ nx: Schema.Struct({ inputs: Schema.Array(Schema.Record(Schema.String, Schema.String)) }) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const ASSETS = emitFiles({ files: { include: ['assets/message.txt', Glob.escape('assets/icon[2].bin')] }, consumer: 'server' });

const FILES = {
    'main.js': "import { readFileSync } from 'node:fs'; import { join } from 'node:path'; const { greet } = await import('./greet.js'); import.meta.main && greet(readFileSync(join(import.meta.dirname, 'assets/message.txt'), 'utf8'), readFileSync(join(import.meta.dirname, 'assets/icon[2].bin')).toString('hex'));",
    'greet.js': "const RegExp = 'a name of its own'; export const greet = (...words) => /[a-z]/v.test(words.at(0)) && console.log(...words);",
    'assets/message.txt': 'a packaged message',
    'assets/icon[2].bin': Uint8Array.of(0, 128, 255),
    'assets/icon2.bin': Uint8Array.of(1, 2),
    'assets/unreferenced.txt': 'not packaged',
};

const PROGRAM = { entry: 'main.js', name: 'greeting' };

// --- [TESTS] ---------------------------------------------------------------------------

test.for([
    { option: 'nothing', build: {}, packed: ['assets/icon[2].bin', 'assets/message.txt', 'greeting.mjs', 'greeting.mjs.map'] },
    { option: 'no source map', build: { sourcemap: false }, packed: ['assets/icon[2].bin', 'assets/message.txt', 'greeting.mjs'] },
    { option: 'a chunk per lazy import', build: { rolldownOptions: { output: { codeSplitting: true, chunkFileNames: '[name].js' } } }, packed: ['assets/icon[2].bin', 'assets/message.txt', 'greet.js', 'greet.js.map', 'greeting.mjs', 'greeting.mjs.map'] },
])('archives the files its entry reads beside it, and no other, where the project states $option', async ({ build, packed }, { project: { bundle } }) => {
    const output = await bundle(FILES, { plugins: [singleExecutable(PROGRAM), ASSETS], build });
    const archive = output.find(({ fileName }) => fileName === 'greeting.zip');
    assert(archive?.type === 'asset');
    assert(typeof archive.source !== 'string');
    const paths = await Stream.make(archive.source).pipe(
        Stream.pipeThroughChannel(Zip.decode()),
        Stream.map(({ header }) => header.path),
        Stream.runCollect,
        Effect.runPromise,
    );

    expect(paths).toStrictEqual(packed);
});

test.for([
    { packed: 'a Node its path names', option: (node: string) => ({ node }), variables: () => ({}), identity: 'v99.1.0' },
    { packed: 'a Node a variable names', option: () => ({ node: { env: 'PACKAGED_NODE' } }), variables: (node: string) => ({ PACKAGED_NODE: node }), identity: 'v99.1.0' },
    { packed: 'the running Node where that variable is unset', option: () => ({ node: { env: 'PACKAGED_NODE' } }), variables: () => ({}), identity: `${version}${platform}${arch}` },
    { packed: 'the running Node', option: () => ({}), variables: () => ({}), identity: `${version}${platform}${arch}` },
])('keys a cached build by the version of $packed, and starts no other Node', async ({ option, variables, identity }, { project: { top, add }, signal }) => {
    await add({ '../../other node/node': '#!/bin/sh\necho v99.1.0\n' });
    const node = join(top, 'other node', 'node');
    await chmod(node, 0o755);
    const { nx } = decodeApi(singleExecutable({ ...PROGRAM, ...option(node) }).api);
    const commands = nx.inputs.flatMap(({ runtime = [] }) => runtime);
    const printed = await Effect.runPromise(Effect.forEach(commands, (command) => runProcess(['/bin/sh', '-c', command], { env: { PATH: '', ...variables(node) }, extendEnv: false, detached: false })).pipe(Effect.provide(layer)), { signal });

    expect(printed.map(({ stdout }) => stdout)).toStrictEqual([`${identity}\n`]);
});

test('refuses hidden source maps', async ({ project: { bundle } }) => {
    await expect(bundle(FILES, { plugins: [singleExecutable(PROGRAM)], build: { sourcemap: 'hidden' } })).rejects.toThrow('sourcemap hidden');
});

test('builds an executable from the Node a variable names, finished by the given commands, that runs current syntax as written, reads its packaged files far from the project and keeps its compiled code for the next start', { timeout: 90_000 }, async ({ project: { top, root, add, bundle }, signal }) => {
    await add(FILES);
    await writeFile(join(root, 'node.exe'), `#!/bin/sh\necho started > "$0.log"\nexec "${execPath}" "$@"\n`, { mode: 0o755 });
    vi.stubEnv('PACKAGED_NODE', join(root, 'node.exe'));
    await bundle({}, { plugins: [singleExecutable({ ...PROGRAM, node: { env: 'PACKAGED_NODE' }, finish: [['chmod', '700']] }), ASSETS], build: { write: true, rolldownOptions: { output: { codeSplitting: true } } } });
    const executable = join(root, 'dist', 'greeting.exe');
    const elsewhere = join(top, 'greeting.exe');
    const { mode } = await stat(executable);
    const outputFiles = await readdir(join(root, 'dist'));
    const log = await readFile(join(root, 'node.exe.log'), 'utf-8');
    await copyFile(executable, elsewhere);
    await rm(root, { recursive: true });
    const { stdout } = await Effect.runPromise(runProcess([elsewhere], { cwd: top, env: { TMPDIR: top }, extendEnv: false, detached: false, stderr: 'inherit' }).pipe(Effect.provide(layer)), { signal });
    const compiled = await readdir(join(top, 'node-compile-cache'), { recursive: true, withFileTypes: true });

    expect(log).toBe('started\n');
    expect(outputFiles).toStrictEqual(['greeting.exe']);
    expect(mode & 0o777).toBe(0o700);
    expect(stdout).toBe('a packaged message 0080ff\n');
    expect(compiled.filter((entry) => entry.isFile())).toHaveLength(2);
});
