import { execFileSync } from 'node:child_process';
import { join } from 'node:path';
import { execute } from '@rasm/nx-rust/executors/cargo';
import { it, prependPath } from '@rasm/testing/nx';
import { describe, expect, vi } from 'vitest';
import { rust, rustPackage, toolchain } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crates = {
    ...toolchain,
    'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[profile.dev]\ndebug-assertions = false\n\n[profile.release]\ndebug-assertions = true\n',
    'crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/kit/src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n',
    'crates/cli/Cargo.toml': '[package]\nname = "cli"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/cli/src/main.rs': 'fn main() {\n    println!("{}", if cfg!(debug_assertions) { "checked" } else { "plain" });\n}\n',
    'crates/cli/src/bin/second.rs': 'fn main() {}\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('install', () => {
    it('installs every binary of the crate into bin of the Cargo install root, built in the release profile', async ({ workspace, onTestFinished }) => {
        vi.stubEnv('CARGO_INSTALL_ROOT', join(workspace.root, '.install'));
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        prependPath(join(workspace.root, '.install/bin'), {});
        const graph = await workspace.install(rustPackage).write(crates).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const { success } = await workspace.execute(execute, graph, 'cli', 'install');

        expect(success).toBe(true);
        expect([execFileSync(...workspace.spawned(join(workspace.root, '.install/bin/cli'), [], { encoding: 'utf-8' })), execFileSync(...workspace.spawned(join(workspace.root, '.install/bin/second'), [], { encoding: 'utf-8' }))]).toStrictEqual(['checked\n', '']);
    });

    it('fails when cargo install fails after its build, a file standing where the bin folder of the install root goes', async ({ workspace, onTestFinished }) => {
        vi.stubEnv('CARGO_INSTALL_ROOT', join(workspace.root, '.install'));
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const graph = await workspace
            .install(rustPackage)
            .write({ ...crates, '.install/bin': '' })
            .graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const { success } = await workspace.execute(execute, graph, 'cli', 'install');

        expect(success).toBe(false);
    });

    it('keeps install when a versioned binary crate gains an integration test target', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...crates,
                'crates/cli/tests/smoke.rs': '#[test]\nfn runs() {}\n',
            })
            .graph(rust);

        expect(graph.nodes['cli']?.data.targets).toHaveProperty('install');
        expect(graph.nodes['cli']?.data.targets).toHaveProperty('test');
    });
});
