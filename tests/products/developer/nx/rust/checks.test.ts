import { execFileSync } from 'node:child_process';
import process from 'node:process';
import rust from '@rasm/nx-rust';
import { runCargo } from '@rasm/nx-rust/executors/cargo/executor';
import { Workspace } from '@rasm/testing/nx/workspace';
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

    test('runs clippy only under -c clippy and omits rustdoc for crates with no lib or bin', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...crates,
                'crates/suite/Cargo.toml': '[package]\nname = "suite"\nedition = "2024"\npublish = false\n\n[[test]]\nname = "smoke"\npath = "main.rs"\n',
                'crates/suite/main.rs': '#[test]\nfn ok() {}\n',
            })
            .graph(rust);

        const kitDefault = await Workspace.targetOptions(runCargo.options, { graph, project: 'kit', target: 'check' });
        const kitClippy = await Workspace.targetOptions(runCargo.options, { graph, project: 'kit', target: 'check', configuration: 'clippy' });
        const suiteDefault = await Workspace.targetOptions(runCargo.options, { graph, project: 'suite', target: 'check' });

        expect(kitDefault.commands.map(({ args }) => args[0])).toStrictEqual(['clippy', 'doc']);
        expect(kitClippy.commands.map(({ args }) => args[0])).toStrictEqual(['clippy']);
        expect(suiteDefault.commands.map(({ args }) => args[0])).toStrictEqual(['clippy']);
    });

    test.for([
        { platform: 'darwin' as const, check: ['clippy', 'dylint', 'doc'], fix: ['clippy', 'dylint'], hasDylintInput: true },
        { platform: 'win32' as const, check: ['clippy', 'doc'], fix: ['clippy'], hasDylintInput: false },
    ])('configures dylint commands and inputs appropriately on $platform', async ({ platform, check, fix, hasDylintInput }, { workspace }) => {
        vi.spyOn(process, 'platform', 'get').mockReturnValue(platform);
        const graph = await workspace
            .write({
                ...crates,
                'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[workspace.metadata.dylint]\nlibraries = [{ path = "crates/lints" }]\n',
                'crates/lints/Cargo.toml': '[package]\nname = "lints"\nedition = "2024"\npublish = false\n\n[lib]\ncrate-type = ["cdylib"]\n',
                'crates/lints/src/lib.rs': '',
            })
            .graph(rust);

        const checkOptions = await Workspace.targetOptions(runCargo.options, { graph, project: 'kit', target: 'check' });
        const fixOptions = await Workspace.targetOptions(runCargo.options, { graph, project: 'kit', target: 'fix' });
        const hasRuntime = (graph.nodes['kit']?.data.targets?.['check']?.inputs ?? []).some((input) => Predicate.hasProperty(input, 'runtime') && input.runtime === 'cargo dylint --version');

        expect([checkOptions.commands.map(({ args }) => args[0]), fixOptions.commands.map(({ args }) => args[0]), hasRuntime]).toStrictEqual([check, fix, hasDylintInput]);
    });
});
