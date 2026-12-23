import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it
    .extend('toolchain', { auto: true }, ({ workspace, scratch }) => {
        vi.stubEnv('CARGO_HOME', scratch('cargo-home-'));
        vi.stubEnv('RUSTC_WRAPPER', '');
        vi.stubEnv('RUSTC_WORKSPACE_WRAPPER', '');
        workspace.install(import.meta.resolve('@rasm/nx-rust/package.json')).write({ 'rust-toolchain.toml': readFileSync(new URL('../../../../../rust-toolchain.toml', import.meta.url), 'utf-8'), 'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n' });
    })
    .extend(
        'cargo',
        ({ workspace }) =>
            (...args: readonly string[]) =>
                spawnSync(...workspace.spawned('cargo', args, { encoding: 'utf-8' })),
    )
    .extend(
        'crates',
        ({ workspace }) =>
            (packages: Readonly<Record<string, { readonly manifest?: string; readonly files: Readonly<Record<string, string>> }>>) =>
                workspace.write(Record.fromEntries(Record.toEntries(packages).flatMap(([name, { manifest = '', files }]) => Record.toEntries({ 'Cargo.toml': `[package]\nname = "${name}"\nversion = "0.1.0"\nedition = "2024"\n${manifest}`, ...files }).map(([path, text]) => [`crates/${name}/${path}`, text] as const)))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
