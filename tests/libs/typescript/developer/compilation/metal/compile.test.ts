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

test('reuses a linked library, relinks for changed AIR or flags, and retries a failed link without replacing the last output', async ({ workspace }) => {
    workspace.write({ 'first.air': 'air-one\n', 'second.air': 'air-two\n' }).commands({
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
    const flags = ['-mmacosx-version-min=27.0'];
    const link = (options: readonly string[], env: NodeJS.ProcessEnv = {}) =>
        workspace.run(execPath, [COMPILER, '--link', 'test-toolchain', workspace.root, output, ...options, '--', join(workspace.root, 'first.air'), join(workspace.root, 'second.air')], { env: { XDG_CACHE_HOME: join(workspace.root, '.cache'), ...env } });
    const library = () => readFileSync(output, 'utf-8');
    const calls = () => readFileSync(join(workspace.root, 'links.log'), 'utf-8').trim().split('\n').length;

    await link([...flags, '']);

    expect(library()).toBe('-mmacosx-version-min=27.0\nair-one\nair-two\n');

    rmSync(output);
    await link(flags);

    expect(library()).toBe('-mmacosx-version-min=27.0\nair-one\nair-two\n');
    expect(calls()).toBe(1);

    workspace.write({ 'second.air': 'air-two-edited\n' });
    await link(flags);

    expect(library()).toContain('air-two-edited');
    expect(calls()).toBe(2);

    await link([...flags, '-frecord-sources']);
    const debug = library();

    expect(debug).toContain('-frecord-sources');
    expect(calls()).toBe(3);

    const unoptimized = [...flags, '-O0'];

    await expect(link(unoptimized, { FAIL_LINK: '1' })).rejects.toSatisfy(matchError(Schema.Struct({ reason: Schema.TaggedStruct('Exited', { code: Schema.Literal(1) }), stderr: Schema.String.check(Schema.isPattern(/transient link failure/v)) })));
    expect(library()).toBe(debug);
    expect(calls()).toBe(4);

    await link(unoptimized);

    expect(library()).toContain('-O0');
    expect(calls()).toBe(5);
});
