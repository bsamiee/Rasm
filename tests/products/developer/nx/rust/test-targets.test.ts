import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { join } from 'node:path';
import rust from '@rasm/nx-rust';
import { cargo } from '@rasm/nx-rust/executors/cargo';
import { it } from '@rasm/testing/nx';
import { describe, expect } from 'vitest';
import { rustPackage, toolchain } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crates = {
    ...toolchain,
    'rust/Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    'rust/crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n',
    'rust/crates/kit/src/lib.rs':
        '/// ```\n/// std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/doc-ran"), "").unwrap();\n/// assert_eq!(kit::double(2), 4);\n/// ```\npub fn double(value: u32) -> u32 {\n    value * 2\n}\n\n#[test]\nfn unit_runs() {\n    std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/unit-ran"), "").unwrap();\n    assert_eq!(double(3), 6);\n}\n',
    'rust/crates/app/Cargo.toml': '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n',
    'rust/crates/app/src/main.rs': 'fn main() {\n    println!("{}", kit::double(1));\n}\n\n#[test]\nfn doubles() {\n    assert_eq!(kit::double(3), 6);\n}\n',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('test', () => {
    it('runs both nextest and documentation tests inside one folded test target', async ({ workspace }) => {
        const graph = await workspace
            .install(rustPackage)
            .write({
                ...crates,
                'rust/.config/nextest.toml': '[profile.default]\nfail-fast = false\n',
            })
            .graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile'], { cwd: join(workspace.root, 'rust') }));

        const { success } = await workspace.execute(cargo, { graph, project: 'kit', target: 'test' });

        expect([success, existsSync(join(workspace.root, 'rust/crates/kit/unit-ran')), existsSync(join(workspace.root, 'rust/crates/kit/doc-ran'))]).toStrictEqual([true, true, true]);
    });

    it('runs only documentation tests when a crate disables unit tests and keeps doctests enabled', async ({ workspace }) => {
        const graph = await workspace
            .install(rustPackage)
            .write({
                ...crates,
                'rust/.config/nextest.toml': '[profile.default]\nfail-fast = false\n',
                'rust/crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n\n[lib]\ntest = false\ndoctest = true\n',
                'rust/crates/kit/src/lib.rs': '/// ```\n/// std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/doc-ran"), "").unwrap();\n/// assert_eq!(kit::double(2), 4);\n/// ```\npub fn double(value: u32) -> u32 {\n    value * 2\n}\n',
            })
            .graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile'], { cwd: join(workspace.root, 'rust') }));

        const { success } = await workspace.execute(cargo, { graph, project: 'kit', target: 'test' });

        expect([success, existsSync(join(workspace.root, 'rust/crates/kit/doc-ran'))]).toStrictEqual([true, true]);
    });
});
