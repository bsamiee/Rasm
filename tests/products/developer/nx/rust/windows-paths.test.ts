import rust from '@rasm/nx-rust';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cargo-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock(import('node:path'), async (actual) => {
    const { win32Path } = await import('@rasm/testing-nx/win32-path');
    return win32Path(await actual());
});

const crates = {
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

// --- [TESTS] ---------------------------------------------------------------------------

describe('Windows path separators', () => {
    test('states roots, inputs, outputs, working folders, and the lock as workspace-relative posix paths, and links each path dependency to the project at its folder', async ({ workspace }) => {
        const graph = await workspace.write({ ...crates, 'Cargo.toml': null }).graph(rust);

        expect(Record.keys(graph.nodes).toSorted()).toStrictEqual(['api_checker_core', 'cli', 'core_kit', 'root']);
        expect(Workspace.unportable(graph)).toStrictEqual([]);
        expect(graph.nodes['cli']?.data.release?.version?.versionActionsOptions).toStrictEqual({ workspace: 'rust/Cargo.toml' });
        expect(graph.nodes['cli']?.data.namedInputs?.['default']).toContain('{workspaceRoot}/rust/Cargo.lock');
        expect(['root', 'cli', 'api_checker_core'].flatMap((project) => graph.dependencies[project] ?? [])).toStrictEqual([
            { source: 'root', target: 'core_kit', type: 'implicit' },
            { source: 'cli', target: 'core_kit', type: 'implicit' },
            { source: 'api_checker_core', target: 'core_kit', type: 'implicit' },
        ]);
    });
});
