import { execFileSync } from 'node:child_process';
import process from 'node:process';
import rust from '@rasm/nx-rust';
import { runCargo } from '@rasm/nx-rust/executors/cargo/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Predicate } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crates = {
    'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    'crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/kit/src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n',
    'crates/app/Cargo.toml': '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n',
    'crates/app/src/main.rs': 'fn main() {\n    println!("{}", kit::one());\n}\n',
};
const lintWorkspace = {
    ...crates,
    'nx.json': '{ "namedInputs": { "default": ["{projectRoot}/**/*", "!{projectRoot}/**/*.md"] } }',
    'Cargo.toml': `${crates['Cargo.toml']}\n[workspace.metadata.dylint]\nlibraries = [{ path = "crates/lints" }]\n`,
    'crates/lints/Cargo.toml': '[package]\nname = "lints"\nedition = "2024"\npublish = false\n\n[lib]\npath = "lib.rs"\ncrate-type = ["cdylib"]\n',
    'crates/lints/lib.rs': '',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('check', () => {
    test.for([
        { case: 'crate holding only binary', project: 'app', files: {}, configuration: undefined, passed: true },
        { case: 'library beside example target that cannot compile', project: 'kit', files: { 'crates/kit/examples/fixture.rs': 'compile_error!("a lint fixture");\n' }, configuration: undefined, passed: true },
        { case: 'unwind-only library, no abort profile', project: 'kit', files: { 'crates/kit/src/lib.rs': '#[cfg(panic = "abort")]\ncompile_error!("unwinding required");\n\npub fn one() -> u32 {\n    1\n}\n' }, configuration: undefined, passed: true },
        {
            case: 'unwind-only library in installable binary closure, abort profile configuration',
            project: 'kit',
            files: { 'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[profile.release-abort]\ninherits = "release"\npanic = "abort"\n', 'crates/kit/src/lib.rs': '#[cfg(panic = "abort")]\ncompile_error!("unwinding required");\n\npub fn one() -> u32 {\n    1\n}\n' },
            configuration: 'release-abort',
            passed: false,
        },
    ])('reports ($passed) $case', async ({ project, files, configuration, passed }, { workspace }) => {
        const graph = await workspace.write({ ...crates, ...files }).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const { success } = await workspace.execute(runCargo, { graph, project, target: 'check', configuration });

        expect(success).toBe(passed);
    });

    test.for([
        { case: 'rustdoc alone', link: 'missing_item', body: '1', clippyPasses: true },
        { case: 'Clippy alone', link: 'one', body: '1 + 0', clippyPasses: false },
        { case: 'both tools', link: 'missing_item', body: '1 + 0', clippyPasses: false },
    ])('retains failures from $case and limits the Clippy configuration to linting', async ({ link, body, clippyPasses }, { workspace }) => {
        const graph = await workspace
            .write({
                ...crates,
                '.cargo/config.toml': '[build]\nwarnings = "deny"\n',
                'crates/kit/src/lib.rs': `/// See [${link}].\npub fn one() -> u32 { ${body} }\n`,
            })
            .graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const checks = await workspace.batch(runCargo, { graph, projects: ['kit'], target: 'check' });
        const clippy = await workspace.execute(runCargo, { graph, project: 'kit', target: 'check', configuration: 'clippy' });

        expect(checks['kit:check']?.success).toBe(false);
        expect(checks['kit:check']?.terminalOutput.includes('identity_op')).toBe(!clippyPasses);
        expect(checks['kit:check']?.terminalOutput.includes('unresolved link')).toBe(link === 'missing_item');
        expect(clippy.success).toBe(clippyPasses);
    });

    test('uses the lint project inputs for checks of a crate outside its dependency graph', async ({ workspace }) => {
        const hash = async (files: Record<string, string>) => workspace.hashed({ graph: await workspace.write(files).graph(rust), project: 'kit', target: 'check' });
        const before = await hash(lintWorkspace);
        const prose = await hash({ 'crates/lints/rules/rule.md': '# Rule\n' });
        const source = await hash({ 'crates/lints/lib.rs': 'pub fn register() {}\n' });

        expect(prose).toBe(before);
        expect(source === before).toBe(process.platform === 'win32');
    });

    test('excludes markdown edits under external path dylint libraries from check hashes while tracking Rust sources', async ({ workspace }) => {
        const externalLint = {
            ...crates,
            'Cargo.toml': `${crates['Cargo.toml']}\n[workspace.metadata.dylint]\nlibraries = [{ path = "dylint/custom" }]\n`,
            'dylint/custom/Cargo.toml': '[workspace]\n\n[package]\nname = "custom"\nedition = "2024"\npublish = false\n\n[lib]\npath = "lib.rs"\ncrate-type = ["cdylib"]\n',
            'dylint/custom/lib.rs': '',
            'dylint/custom/rules/rule.md': '# Rule\n',
        };
        const hash = async (files: Record<string, string>) => workspace.hashed({ graph: await workspace.write(files).graph(rust), project: 'kit', target: 'check' });
        const before = await hash(externalLint);
        const prose = await hash({ 'dylint/custom/rules/rule.md': '# Rule updated\n' });
        const source = await hash({ 'dylint/custom/lib.rs': 'pub fn register() {}\n' });

        expect(prose).toBe(before);
        expect(source === before).toBe(process.platform === 'win32');
    });

    test.for([
        { platform: 'darwin' as const, check: ['clippy', 'dylint', 'doc'], fix: ['clippy', 'dylint'], hasDylintInput: true },
        { platform: 'win32' as const, check: ['clippy', 'doc'], fix: ['clippy'], hasDylintInput: false },
    ])('configures dylint commands and inputs appropriately on $platform', async ({ platform, check, fix, hasDylintInput }, { workspace }) => {
        vi.spyOn(process, 'platform', 'get').mockReturnValue(platform);
        const graph = await workspace.write(lintWorkspace).graph(rust);

        const checkOptions = await Workspace.targetOptions(runCargo.options, { graph, project: 'kit', target: 'check' });
        const fixOptions = await Workspace.targetOptions(runCargo.options, { graph, project: 'kit', target: 'fix' });
        const hasRuntime = (graph.nodes['kit']?.data.targets?.['check']?.inputs ?? []).some((input) => Predicate.hasProperty(input, 'runtime') && input.runtime === 'cargo dylint --version');

        expect([checkOptions.commands.map(({ args }) => args[0]), fixOptions.commands.map(({ args }) => args[0]), hasRuntime]).toStrictEqual([check, fix, hasDylintInput]);
    });
});
