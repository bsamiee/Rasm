import rust from '@rasm/nx-rust';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { toolchain } from '#/fixtures';

vi.mock(import('node:path'), async (actual) => {
    const { windows } = await import('@rasm/testing/path');
    return windows(await actual());
});

// --- [CONSTANTS] -----------------------------------------------------------------------

const crates = {
    ...toolchain,
    'rust/Cargo.toml': '[package]\nname = "root"\nversion = "0.1.0"\nedition = "2024"\n\n[workspace]\nresolver = "3"\nmembers = ["crates/*", "api-checker/core"]\n\n[dependencies]\ncore-kit = { path = "crates/core-kit", version = "0.1.0" }\n',
    'rust/src/lib.rs': '',
    'rust/.config/nextest.toml': '[profile.default]\nfail-fast = false\n',
    'rust/crates/core-kit/Cargo.toml': '[package]\nname = "core-kit"\nversion = "0.1.0"\nedition = "2024"\nreadme = "../../docs/core-kit.md"\n',
    'rust/crates/core-kit/src/lib.rs': '',
    'rust/docs/core-kit.md': '# core-kit\n',
    'rust/crates/cli/Cargo.toml': '[package]\nname = "cli"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncore-kit = { path = "../core-kit", version = "0.1.0" }\n',
    'rust/crates/cli/src/main.rs': 'fn main() {}\n',
    'rust/api-checker/core/Cargo.toml': '[package]\nname = "api-checker-core"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncore-kit = { path = "../../crates/core-kit", version = "0.1.0" }\n',
    'rust/api-checker/core/src/lib.rs': '',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Windows path separators', () => {
    it('states roots, inputs, outputs, working folders, and the lock as workspace-relative posix paths', async ({ workspace }) => {
        const graph = await workspace.write(crates).graph(rust);

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['api_checker_core', 'cli', 'core_kit', 'root']);
        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect(graph.nodes['cli']?.data.release?.version?.versionActionsOptions).toStrictEqual({ workspace: 'rust/Cargo.toml', lock: 'rust/Cargo.lock' });
    });

    it('links each path dependency to the project at its folder, the root crate and a parent-relative path included', async ({ workspace }) => {
        const graph = await workspace.write(crates).graph(rust);

        expect(['root', 'cli', 'api_checker_core'].flatMap((project) => graph.dependencies[project] ?? [])).toStrictEqual([
            { source: 'root', target: 'core_kit', type: 'implicit' },
            { source: 'cli', target: 'core_kit', type: 'implicit' },
            { source: 'api_checker_core', target: 'core_kit', type: 'implicit' },
        ]);
    });
});
