import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema } from 'effect';
import { expect } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const COMPILER = fileURLToPath(import.meta.resolve('@rasm/compilation/metal/compile'));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = Workspace.it.extend('compiler', ({ workspace }) => {
    const at = (path: string) => join(workspace.root, path);
    return { at, read: (path: string) => readFileSync(at(path), 'utf-8'), run: (args: readonly string[], env?: NodeJS.ProcessEnv) => workspace.run(execPath, [COMPILER, ...args], { env: { XDG_CACHE_HOME: at('.cache'), ...env } }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it('passes empty operands to the compiler and drops stray empty words', async ({ workspace, compiler }) => {
    const options = ['-I', '', '-DDEBUG', '-Xclang', '', '-D', '', '-U', '', '-O2'];
    workspace.write({ 'shader.metal': '' }).commands({
        xcrun: `
shift 3
printf '%s\\n' "$@" > "$(printf '%s\\n' "$@" | tail -n 1)"
`,
    });
    await compiler.run(['test-toolchain', workspace.root, '', compiler.at('shader.metal'), compiler.at('shader.air'), '', ...options]);

    expect(compiler.read('shader.air').split('\n').slice(0, options.length)).toStrictEqual(options);
});

it('relinks for changed AIR, configuration or flags and retries a failed link without replacing the last output', async ({ workspace, compiler }) => {
    workspace.write({ 'first.air': 'air-one\n', 'second.air': 'air-two\n', 'link.cfg': '-O1\n' }).commands({
        xcrun: `
shift 3
printf '%s\\n' "$*" >> links.log
[ -z "$FAIL_LINK" ] || { printf 'transient link failure\\n' >&2; exit 1; }
for arg in "$@"; do
    case "$arg" in
        -o) break ;;
        -*) printf '%s\\n' "$arg" ;;
        *) cat "$arg" ;;
    esac
done > "$(printf '%s\\n' "$@" | tail -n 1)"
`,
    });
    const output = 'out/library.metallib';
    const state = () => ({ library: compiler.read(output), calls: compiler.read('links.log').trim().split('\n').length });

    const link = async (edit: Parameters<Workspace['write']>[0], extra: readonly string[] = [], env?: NodeJS.ProcessEnv) => {
        workspace.write(edit);
        await compiler.run(['--link', 'test-toolchain', workspace.root, compiler.at(output), '-mmacosx-version-min=27.0', '--config', 'link.cfg', ...extra, '--', compiler.at('first.air'), compiler.at('second.air')], env);
        return state();
    };

    const expected = (calls: number, options: string, second = 'air-two-edited') => ({ calls, library: `-mmacosx-version-min=27.0\n--config\n${options}\nair-one\n${second}\n` });
    const cold = expected(1, '-O1', 'air-two');
    const recorded = expected(4, '-O2\n-frecord-sources');

    await expect(link({}, [''])).resolves.toStrictEqual(cold);
    await expect(link({ [output]: null })).resolves.toStrictEqual(cold);
    await expect(link({ 'second.air': 'air-two-edited\n' })).resolves.toStrictEqual(expected(2, '-O1'));
    await expect(link({ 'link.cfg': '-O2\n' })).resolves.toStrictEqual(expected(3, '-O2'));
    await expect(link({}, ['-frecord-sources'])).resolves.toStrictEqual(recorded);
    await expect(link({}, ['-O0'], { FAIL_LINK: '1' })).rejects.toSatisfy(matchError(Schema.Struct({ reason: Schema.TaggedStruct('Exited', { code: Schema.Literal(1) }), stderr: Schema.String.check(Schema.isPattern(/transient link failure/v)) })));
    expect(state()).toStrictEqual({ ...recorded, calls: 5 });
    await expect(link({}, ['-O0'])).resolves.toStrictEqual(expected(6, '-O2\n-O0'));
});
