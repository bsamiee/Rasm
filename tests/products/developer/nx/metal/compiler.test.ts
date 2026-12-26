import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { Workspace } from '@rasm/testing-nx/workspace';
import { describe, expect, vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const COMPILER = fileURLToPath(import.meta.resolve('@rasm/nx-metal/compile.node'));
const test = Workspace.it;

// --- [TESTS] ---------------------------------------------------------------------------

describe('metal link cache', () => {
    test('reuses a linked metallib on identical inputs and flags, and re-links when an air input or flag changes', ({ workspace, scratch }) => {
        const cache = scratch('store-');
        const log = join(workspace.root, 'links.log');
        const firstAir = join(workspace.root, 'first.air');
        const secondAir = join(workspace.root, 'second.air');
        const output = join(workspace.root, 'out/library.metallib');
        workspace.write({ 'first.air': 'air-one\n', 'second.air': 'air-two\n' }).commands({
            xcrun: `
out=""
inputs=""
flags=""
shift 3
for arg in "$@"; do
    case "$prev" in
        -o) out="$arg"; prev=""; continue ;;
    esac
    case "$arg" in
        -o) prev="-o" ;;
        -*) flags="$flags $arg" ;;
        *) inputs="$inputs $arg" ;;
    esac
done
printf 'x\\n' >> "$LINK_LOG"
[ -n "$FAIL_LINK" ] && { printf 'transient link failure\\n' >&2; exit 1; }
printf 'linked:%s\\n' "$flags" > "$out"
for f in $inputs; do
    cat "$f" >> "$out"
done
`,
        });
        vi.stubEnv('XDG_CACHE_HOME', cache);
        vi.stubEnv('LINK_LOG', log);

        const link = (flags: readonly string[]) => spawnSync(process.execPath, [COMPILER, '--link', 'test-toolchain', workspace.root, output, ...flags, '--', firstAir, secondAir], { env: process.env, encoding: 'utf-8' });
        const calls = () => readFileSync(log, 'utf-8').trim().split('\n').filter(Boolean).length;

        const first = link(['-mmacosx-version-min=26.0', '']);
        const firstBytes = readFileSync(output, 'utf-8');

        expect(first.status).toBe(0);
        expect(calls()).toBe(1);

        const reused = link(['-mmacosx-version-min=26.0']);

        expect(reused.status).toBe(0);
        expect(calls()).toBe(1);
        expect(readFileSync(output, 'utf-8')).toBe(firstBytes);

        workspace.write({ 'second.air': 'air-two-edited\n' });
        const updated = link(['-mmacosx-version-min=26.0']);

        expect(updated.status).toBe(0);
        expect(calls()).toBe(2);
        expect(readFileSync(output, 'utf-8')).toContain('air-two-edited');

        const debug = link(['-mmacosx-version-min=26.0', '-frecord-sources']);

        expect(debug.status).toBe(0);
        expect(calls()).toBe(3);
        expect(readFileSync(output, 'utf-8')).toContain('-frecord-sources');

        vi.stubEnv('FAIL_LINK', '1');
        const failed = link(['-mmacosx-version-min=26.0', '-O0']);

        expect(failed.status).toBe(1);
        expect(failed.stderr).toContain('transient link failure');
        expect(calls()).toBe(4);

        vi.stubEnv('FAIL_LINK', '');
        const retried = link(['-mmacosx-version-min=26.0', '-O0']);

        expect(retried.status).toBe(0);
        expect(calls()).toBe(5);
        expect(readFileSync(output, 'utf-8')).toContain('-O0');
    });
});
