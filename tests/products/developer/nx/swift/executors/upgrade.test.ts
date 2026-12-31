import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { upgradeExecutor } from '@rasm/nx-swift/executors/upgrade/executor';
import { test } from '@rasm/testing-nx/xcode-workspace';
import { Array, Formatter, Number } from 'effect';
import { expect, vi } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

test('starts no more git and swift processes at once than the run has slots, and still moves every requirement', async ({ workspace }) => {
    const { root } = workspace;
    const urls = Array.makeBy(6, (index) => `https://example.com/kit-${index}.git`);
    const manifest = (version: string) => `let package = Package(name: "App", dependencies: [${urls.map((url) => `.package(url: "${url}", from: "${version}")`).join(', ')}])\n`;
    const node = (identity: string, dependencies: readonly unknown[]) => ({ identity, version: '1.0.0', path: root, dependencies });
    const log = join(root, 'processes.txt');
    execFileSync(...workspace.spawned('mkfifo', ['ready']));
    const countedAnswer = (answer: string) => `echo + >> '${log}'
exec {ready}<> '${root}/ready'
mkdir '${root}/first' 2>/dev/null && { read -rt 5 -u "$ready" || exit 72; } || echo ready >&"$ready"
${answer}
echo - >> '${log}'`;
    workspace
        .write({
            'Package.swift': manifest('1.0.0'),
            'graph.json': Formatter.formatJson(
                node(
                    'app',
                    urls.map((_, index) => node(`kit-${index}`, [])),
                ),
            ),
        })
        .commands({
            git: `case "$*" in *for-each-ref*) printf 'v1.0.0\\t2026-01-01T10:00:00+00:00\\nv1.1.0\\t2026-02-01T10:00:00+00:00\\n';; *fetch*) ${countedAnswer(':')};; esac`,
            swift: `case "$*" in *show-dependencies*) ${countedAnswer(`cat '${root}/graph.json'`)};; *dump-package*) ${countedAnswer(`echo '{"dependencies":[]}'`)};; esac`,
        });
    vi.stubEnv('NX_PARALLEL', '2');

    const { success } = await workspace.capture(() =>
        upgradeExecutor({ dryRun: false, packages: [], requirements: urls.map((url) => ({ package: '.', url, from: '1.0.0' })), containers: [] }, workspace.context({ graph: { nodes: { App: { name: 'App', type: 'app', data: { root: '.' } } }, dependencies: {} }, project: 'App', target: 'upgrade' })),
    );
    const running = Array.scan(readFileSync(log, 'utf-8').trim().split('\n'), 0, (now, mark) => now + (mark === '+' ? 1 : -1));

    expect({ success, manifest: readFileSync(join(root, 'Package.swift'), 'utf-8') }).toStrictEqual({ success: true, manifest: manifest('1.1.0') });
    expect(Array.max(running, Number.Order)).toBe(2);
    expect(workspace.printed.match(/kit-\d\.git 1\.0\.0 -> 1\.1\.0/gv)).toHaveLength(6);
});
