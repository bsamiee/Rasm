import { readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath } from 'node:url';
import { matchError } from '@rasm/testing-nx/match-error';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Schema } from 'effect';
import { expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const COMPILER = fileURLToPath(import.meta.resolve('@rasm/compilation/metal/compile'));
const test = Workspace.it;

// --- [TESTS] ---------------------------------------------------------------------------

test('relinks for changed AIR, configuration or flags and retries a failed link without replacing the last output', async ({ workspace }) => {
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
    const output = join(workspace.root, 'out/library.metallib');
    const flags = ['-mmacosx-version-min=27.0', '--config', 'link.cfg'];
    const link = (options: readonly string[], env: NodeJS.ProcessEnv = {}) =>
        workspace.run(execPath, [COMPILER, '--link', 'test-toolchain', workspace.root, output, ...options, '--', join(workspace.root, 'first.air'), join(workspace.root, 'second.air')], { env: { XDG_CACHE_HOME: join(workspace.root, '.cache'), ...env } });
    const library = () => readFileSync(output, 'utf-8');
    const calls = () => readFileSync(join(workspace.root, 'links.log'), 'utf-8').trim().split('\n').length;

    await link([...flags, '']);
    const cold = library();

    expect(cold).toBe('-mmacosx-version-min=27.0\n--config\n-O1\nair-one\nair-two\n');

    rmSync(output);
    await link(flags);

    expect(library()).toBe(cold);
    expect(calls()).toBe(1);

    workspace.write({ 'second.air': 'air-two-edited\n' });
    await link(flags);
    const edited = library();

    expect(edited).toBe(cold.replace('air-two', 'air-two-edited'));
    expect(calls()).toBe(2);

    workspace.write({ 'link.cfg': '-O2\n' });
    await link(flags);

    expect(library()).toBe(edited.replace('-O1', '-O2'));
    expect(calls()).toBe(3);

    await link([...flags, '-frecord-sources']);
    const debug = library();

    expect(debug).toContain('-frecord-sources');
    expect(calls()).toBe(4);

    const unoptimized = [...flags, '-O0'];

    await expect(link(unoptimized, { FAIL_LINK: '1' })).rejects.toSatisfy(matchError(Schema.Struct({ reason: Schema.TaggedStruct('Exited', { code: Schema.Literal(1) }), stderr: Schema.String.check(Schema.isPattern(/transient link failure/v)) })));
    expect(library()).toBe(debug);
    expect(calls()).toBe(5);

    await link(unoptimized);

    expect(library()).toContain('-O0');
    expect(calls()).toBe(6);
});

test('keeps an empty operand with its option and leaves out an empty word that stands alone', async ({ workspace }) => {
    workspace.write({ 'unit.metal': '' }).commands({
        xcrun: `
shift 3
printf '%s\\n' "$@" > words.log
for output in "$@"; do :; done
printf 'unit.air: unit.metal\\n' > "$output.d"
printf 'air\\n' > "$output"
`,
    });
    const at = (path: string) => join(workspace.root, path);

    await workspace.run(execPath, [COMPILER, 'test-toolchain', workspace.root, '', at('unit.metal'), at('out/unit.air'), '-I', '', '-DDEBUG', '', '-O2'], { env: { XDG_CACHE_HOME: at('.cache') } });

    expect(readFileSync(at('words.log'), 'utf-8').split('\n').slice(0, 4)).toStrictEqual(['-I', '', '-DDEBUG', '-O2']);
    expect(readFileSync(at('out/unit.air'), 'utf-8')).toBe('air\n');
});
