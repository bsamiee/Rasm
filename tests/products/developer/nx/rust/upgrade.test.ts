import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import rust from '@rasm/nx-rust';
import { upgrade } from '@rasm/nx/executors/upgrade/executor';
import { describe, expect } from 'vitest';
import { test } from '#/rust-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const plainWorkspace = { 'package.json': '{ "name": "repo", "private": true, "nx": {} }', 'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n', 'crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n', 'crates/kit/src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n' };

const lintedWorkspace = {
    ...plainWorkspace,
    'Cargo.toml': `${plainWorkspace['Cargo.toml']}\n[workspace.metadata.dylint]\nlibraries = [{ path = "crates/lints" }]\n`,
    'crates/lints/Cargo.toml': '[package]\nname = "lints"\nedition = "2024"\npublish = false\n\n[lib]\ncrate-type = ["cdylib"]\n',
    'crates/lints/src/lib.rs': '',
};

const cargoStub = ['root="${0%/*}/.."', String.raw`printf 'cargo %s\n' "$*" >> "$root/calls.txt"`].join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('upgrade target', () => {
    test('omits dylint upgrade when the workspace declares no dylint libraries', async ({ workspace }) => {
        const graph = await workspace.write(plainWorkspace).graph(rust);
        workspace.commands({ cargo: cargoStub }, { path: '' });

        const { success } = await workspace.execute(upgrade, { graph, project: 'repo', target: 'upgrade' });
        const calls = readFileSync(join(workspace.root, 'calls.txt'), 'utf-8').trim().split('\n');

        expect([success, calls]).toStrictEqual([true, ['cargo upgrade --incompatible allow --ignore-rust-version --recursive=false', 'cargo update', 'cargo clean']]);
    });

    test('runs dry-run previews for cargo upgrade and update without running dylint upgrade', async ({ workspace }) => {
        const graph = await workspace.write(lintedWorkspace).graph(rust);
        workspace.commands({ cargo: cargoStub }, { path: '' });

        const { success } = await workspace.execute(upgrade, { graph, project: 'repo', target: 'upgrade' }, { dryRun: true });
        const calls = readFileSync(join(workspace.root, 'calls.txt'), 'utf-8').trim().split('\n');

        expect([success, calls]).toStrictEqual([true, ['cargo upgrade --incompatible allow --ignore-rust-version --recursive=false --dry-run', 'cargo update --dry-run']]);
    });
});
