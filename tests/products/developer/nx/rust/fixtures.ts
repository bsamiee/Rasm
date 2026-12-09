import { readFileSync } from 'node:fs';
import { Workspace } from '@rasm/testing/nx/workspace';

const { it } = Workspace;

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = it
    .extend('cargo', { auto: true }, ({ workspace }) => workspace.install(import.meta.resolve('@rasm/nx-rust/package.json')).write({ 'rust-toolchain.toml': readFileSync(new URL('../../../../../rust-toolchain.toml', import.meta.url), 'utf-8') }))
    .extend('shared', () => ({
        'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
        'crates/common/Cargo.toml': '[package]\nname = "common"\nversion = "0.1.0"\nedition = "2024"\n\n[features]\nextra = []\n',
        'crates/common/src/lib.rs': '#[cfg(feature = "extra")]\ncompile_error!("extra is on");\n\npub fn one() -> u32 {\n    1\n}\n',
        'crates/a/Cargo.toml': '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncommon = { path = "../common", version = "0.1.0" }\n',
        'crates/a/src/lib.rs': 'pub fn a() -> u32 {\n    common::one()\n}\n',
        'crates/b/Cargo.toml': '[package]\nname = "b"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncommon = { path = "../common", version = "0.1.0", features = ["extra"] }\n',
        'crates/b/src/lib.rs': 'pub fn b() -> u32 {\n    common::one()\n}\n',
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
