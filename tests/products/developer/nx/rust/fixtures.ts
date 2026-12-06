import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { workspaceRoot } from '@nx/devkit';

// --- [CONSTANTS] -----------------------------------------------------------------------

const rustPackage = import.meta.resolve('@rasm/nx-rust/package.json');
const toolchain = { 'rust-toolchain.toml': readFileSync(join(workspaceRoot, 'rust-toolchain.toml'), 'utf-8') };
const shared = {
    ...toolchain,
    'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    'crates/common/Cargo.toml': '[package]\nname = "common"\nversion = "0.1.0"\nedition = "2024"\n\n[features]\nextra = []\n',
    'crates/common/src/lib.rs': '#[cfg(feature = "extra")]\ncompile_error!("extra is on");\n\npub fn one() -> u32 {\n    1\n}\n',
    'crates/a/Cargo.toml': '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncommon = { path = "../common", version = "0.1.0" }\n',
    'crates/a/src/lib.rs': 'pub fn a() -> u32 {\n    common::one()\n}\n',
    'crates/b/Cargo.toml': '[package]\nname = "b"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncommon = { path = "../common", version = "0.1.0", features = ["extra"] }\n',
    'crates/b/src/lib.rs': 'pub fn b() -> u32 {\n    common::one()\n}\n',
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { default as rust } from '@rasm/nx-rust';
export { rustPackage, shared, toolchain };
