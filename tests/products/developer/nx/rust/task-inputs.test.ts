import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { platform } from 'node:process';
import rust from '@rasm/nx-rust';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cargo-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const PACKAGES = { kit: { files: { 'src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n' } }, app: { manifest: '\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n', files: { 'src/main.rs': 'fn main() {\n    println!("{}", kit::one());\n}\n', 'notes/plan.md': '# plan\n' } } };

const it = test.extend('hashed', ({ workspace }) =>
    async (project: string, target: string, files: Readonly<Record<string, string>>) =>
        workspace.hashed({ graph: await workspace.write(files).graph(rust), project, target }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('sources', () => {
    it.for([
        { case: 'the crate it depends on', project: 'app', target: 'build', files: {}, ignored: { 'crates/app/notes/plan.md': '# plan, revised\n' }, read: { 'crates/kit/src/lib.rs': 'pub fn one() -> u32 {\n    2 - 1\n}\n' } },
        {
            case: 'the readme packaged with its dependency',
            project: 'app',
            target: 'pack',
            files: { 'crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\nreadme = "ABOUT.md"\n', 'crates/kit/ABOUT.md': '# kit\n' },
            ignored: { 'crates/kit/NOTES.md': '# notes\n' },
            read: { 'crates/kit/ABOUT.md': '# kit, revised\n' },
        },
        {
            case: 'an input its [package.metadata.nx] table states',
            project: 'kit',
            target: 'check',
            files: { 'crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n\n[package.metadata.nx.targets.check]\ninputs = ["...", "{workspaceRoot}/tools/lock/**/*"]\n', 'tools/lock/state.txt': 'one\n' },
            ignored: { 'tools/other/state.txt': 'one\n' },
            read: { 'tools/lock/state.txt': 'two\n' },
        },
    ])('hashes $case into the $target task of $project, and no file beside it that cargo never reads', async ({ project, target, files, ignored, read }, { crates, hashed }) => {
        crates(PACKAGES);
        const before = await hashed(project, target, files);

        const unread = await hashed(project, target, ignored);
        const edited = await hashed(project, target, read);

        expect([unread === before, edited === before]).toStrictEqual([true, false]);
    });
});

describe('Dylint libraries', () => {
    it.for([
        { library: 'a member of the workspace', folder: 'crates/lints', preamble: '' },
        { library: 'a workspace of its own', folder: 'dylint/lints', preamble: '[workspace]\n\n' },
    ])('hashes sources of a Dylint library that is $library only on platforms running Dylint', async ({ folder, preamble }, { workspace, crates, hashed }) => {
        crates(PACKAGES);
        const target = platform === 'win32' ? 'check--clippy' : 'check--dylint';
        const before = await hashed('kit', target, {
            'Cargo.toml': `${readFileSync(join(workspace.root, 'Cargo.toml'), 'utf-8')}\n[workspace.metadata.dylint]\nlibraries = [{ path = "${folder}" }]\n`,
            [`${folder}/Cargo.toml`]: `${preamble}[package]\nname = "lints"\nedition = "2024"\npublish = false\n\n[lib]\ncrate-type = ["cdylib"]\n`,
            [`${folder}/src/lib.rs`]: '',
        });

        const unread = await hashed('kit', target, { [`${folder}/rules/rule.md`]: '# Rule\n' });
        const edited = await hashed('kit', target, { [`${folder}/src/lib.rs`]: 'pub fn register() {}\n' });

        expect([unread === before, edited === before]).toStrictEqual([true, platform === 'win32']);
    });
});

describe('Clippy configuration', () => {
    it.for([
        { case: 'a relative [env] row names from the folder holding .cargo', row: '{ value = ".config", relative = true }', variable: undefined, read: 'nested/.config/clippy.toml' },
        { case: 'the process variable names over an [env] row', row: '{ value = ".config", relative = true }', variable: 'other', read: 'nested/other/clippy.toml' },
        { case: 'a forced [env] row names over the process variable', row: '{ value = ".config", relative = true, force = true }', variable: 'other', read: 'nested/.config/clippy.toml' },
    ])('hashes into the check of a crate only the clippy.toml $case', async ({ row, variable, read }, { workspace, hashed }) => {
        vi.stubEnv('CLIPPY_CONF_DIR', variable);
        const folders = ['other/clippy.toml', 'nested/other/clippy.toml', 'nested/.config/clippy.toml', 'nested/crates/kit/other/clippy.toml'];
        const limited = (files: readonly string[], limit: number) => Record.fromIterableWith(files, (file) => [file, `too-many-arguments-threshold = ${limit}\n`]);
        const manifest = readFileSync(join(workspace.root, 'Cargo.toml'), 'utf-8');
        workspace.write({ 'Cargo.toml': null });
        const before = await hashed('kit', 'check--clippy', {
            'nested/Cargo.toml': manifest,
            'nested/.cargo/config.toml': `[env]\nCLIPPY_CONF_DIR = ${row}\n`,
            'nested/crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n',
            'nested/crates/kit/src/lib.rs': PACKAGES.kit.files['src/lib.rs'],
            ...limited(folders, 7),
        });

        const unread = await hashed(
            'kit',
            'check--clippy',
            limited(
                folders.filter((file) => file !== read),
                1,
            ),
        );
        const edited = await hashed('kit', 'check--clippy', limited([read], 1));

        expect([unread === before, edited === before]).toStrictEqual([true, false]);
    });
});

describe('feature unification', () => {
    it.for([
        { case: 'workspace unification under its unstable gate', configured: 'workspace', enabled: true, variable: undefined, unified: true },
        { case: 'workspace unification the environment states over a selected row', configured: 'selected', enabled: true, variable: 'workspace', unified: true },
        { case: 'a workspace row cargo ignores without the unstable gate', configured: 'workspace', enabled: false, variable: undefined, unified: false },
    ])('hashes the features an unrelated member turns on exactly where cargo compiles them in, under $case', async ({ configured, enabled, variable, unified }, { crates, cargo, hashed }) => {
        vi.stubEnv('CARGO_RESOLVER_FEATURE_UNIFICATION', variable);
        const reading = (features: string) => ({ manifest: `\n[dependencies]\ncommon = { path = "../common", version = "0.1.0"${features} }\n`, files: PACKAGES.kit.files });
        crates({ common: { manifest: '\n[features]\nextra = []\n', files: { 'src/lib.rs': '#[cfg(feature = "extra")]\ncompile_error!("extra is on");\n' } }, selected: reading(''), unrelated: reading(', features = ["extra"]') }).write({
            '.cargo/config.toml': `${enabled ? '[unstable]\nfeature-unification = true\n\n' : ''}[resolver]\nfeature-unification = "${configured}"\n`,
        });
        const compiles = () => cargo('check', '--package', 'selected', '--quiet').status === 0;
        const compiled = compiles();
        const before = await hashed('selected', 'check--clippy', {});

        crates({ unrelated: reading('') });
        const after = await hashed('selected', 'check--clippy', {});

        expect([compiled !== compiles(), before !== after]).toStrictEqual([unified, unified]);
    });
});
