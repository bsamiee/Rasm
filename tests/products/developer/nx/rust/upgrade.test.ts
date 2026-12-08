import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import rust from '@rasm/nx-rust';
import { upgradeRust } from '@rasm/nx-rust/executors/upgrade';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { describe, expect } from 'vitest';
import { rustPackage } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const workspaceFiles = {
    'package.json': '{ "name": "repo", "private": true, "nx": {} }',
    'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[workspace.metadata.dylint]\nlibraries = [{ path = "crates/lints" }]\n',
    'crates/lints/Cargo.toml': '[package]\nname = "lints"\nedition = "2024"\npublish = false\n\n[lib]\ncrate-type = ["cdylib"]\n',
    'crates/lints/src/lib.rs': '',
    'crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/kit/src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n',
};

const cargoStub = [
    'root="${0%/*}/.."',
    'log="$root/calls.txt"',
    'if [ "$1" = "metadata" ]; then',
    '  root="$(cd "$root" && pwd)"',
    String.raw`  printf '{"workspace_root":"%s","packages":[{"manifest_path":"%s/crates/kit/Cargo.toml","dependencies":[]}]}\n' "$root" "$root"`,
    '  exit 0',
    'fi',
    String.raw`printf 'cargo %s\n' "$*" >> "$log"`,
].join('\n');

const tombiStub = ['root="${0%/*}/.."', String.raw`printf 'tombi %s\n' "$*" >> "$root/calls.txt"`].join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('upgrade executor', () => {
    it('runs dylint upgrade first, cargo upgrade, tombi format when installed, and cargo update', async ({ workspace }) => {
        const graph = await workspace.install(rustPackage).write(workspaceFiles).graph(rust);
        Workspace.prependPath(join(workspace.root, '.bin'), { cargo: cargoStub, tombi: tombiStub });

        const { success } = await workspace.execute(upgradeRust, { graph, project: 'repo', target: 'upgrade--cargo' });
        const calls = readFileSync(join(workspace.root, 'calls.txt'), 'utf-8').trim().split('\n');

        expect([success, calls[0], calls[1], calls[3]]).toStrictEqual([true, 'cargo dylint upgrade --quiet', 'cargo upgrade --incompatible allow', 'cargo update']);
        expect(calls[2]).toMatch(/^tombi format --quiet .*Cargo\.toml/u);
    });

    it('skips tombi format cleanly when tombi is absent', async ({ workspace }) => {
        const graph = await workspace.install(rustPackage).write(workspaceFiles).graph(rust);
        Workspace.replacePath(join(workspace.root, '.bin'), { cargo: cargoStub });

        const { success } = await workspace.execute(upgradeRust, { graph, project: 'repo', target: 'upgrade--cargo' });
        const calls = readFileSync(join(workspace.root, 'calls.txt'), 'utf-8').trim().split('\n');

        expect([success, calls]).toStrictEqual([true, ['cargo dylint upgrade --quiet', 'cargo upgrade --incompatible allow', 'cargo update']]);
    });

    it('forwards --dry-run without running dylint or tombi', async ({ workspace }) => {
        const graph = await workspace.install(rustPackage).write(workspaceFiles).graph(rust);
        Workspace.replacePath(join(workspace.root, '.bin'), { cargo: cargoStub, tombi: tombiStub });

        const { success } = await upgradeRust({ cwd: '.', dylint: true, dryRun: true }, workspace.context({ graph, project: 'repo', target: 'upgrade--cargo' }));
        const calls = readFileSync(join(workspace.root, 'calls.txt'), 'utf-8').trim().split('\n');

        expect([success, calls]).toStrictEqual([true, ['cargo upgrade --incompatible allow --dry-run', 'cargo update --dry-run']]);
    });

    it('honors custom upgradeCargoTargetName and upgradeTargetName overrides', async ({ workspace }) => {
        const graph = await workspace.install(rustPackage).write(workspaceFiles).graph(rust, { upgradeCargoTargetName: 'upgrade--crates', upgradeTargetName: 'bump' });
        const targets = graph.nodes['repo']?.data.targets ?? {};

        expect([targets['upgrade--crates']?.executor, targets['bump']?.executor, targets['upgrade']]).toStrictEqual(['@rasm/nx-rust:upgrade', 'nx:noop', undefined]);
    });
});
