import { execFileSync } from 'node:child_process';
import process from 'node:process';
import rust from '@rasm/nx-rust';
import { cargo } from '@rasm/nx-rust/executors/cargo';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { describe, expect, vi } from 'vitest';
import { rustPackage, toolchain } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crates = {
    ...toolchain,
    'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    'crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/kit/src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n',
    'crates/app/Cargo.toml': '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n',
    'crates/app/src/main.rs': 'fn main() {\n    println!("{}", kit::one());\n}\n',
};
const ABORTING = '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[profile.release-abort]\ninherits = "release"\npanic = "abort"\n';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('check', () => {
    it.for([
        { case: 'a crate holding only a binary', project: 'app', files: {}, passed: true },
        { case: 'a library beside an example target that cannot compile', project: 'kit', files: { 'crates/kit/examples/fixture.rs': 'compile_error!("a lint fixture");\n' }, passed: true },
        { case: 'an unwind-only library, no abort profile', project: 'kit', files: { 'crates/kit/src/lib.rs': '#[cfg(panic = "abort")]\ncompile_error!("unwinding required");\n\npub fn one() -> u32 {\n    1\n}\n' }, passed: true },
        { case: 'an unwind-only library in a binary closure, an abort profile', project: 'kit', files: { 'Cargo.toml': ABORTING, 'crates/kit/src/lib.rs': '#[cfg(panic = "abort")]\ncompile_error!("unwinding required");\n\npub fn one() -> u32 {\n    1\n}\n' }, passed: false },
    ])('reports ($passed) $case', async ({ project, files, passed }, { workspace }) => {
        const graph = await workspace
            .install(rustPackage)
            .write({ ...crates, ...files })
            .graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const { success } = await workspace.execute(cargo, { graph, project, target: 'check' });

        expect(success).toBe(passed);
    });

    it('runs clippy alone under -c clippy and omits rustdoc for crates with no lib or bin', async ({ workspace }) => {
        const graph = await workspace
            .install(rustPackage)
            .write({
                ...crates,
                'crates/suite/Cargo.toml': '[package]\nname = "suite"\nedition = "2024"\npublish = false\n\n[[test]]\nname = "smoke"\npath = "main.rs"\n',
                'crates/suite/main.rs': '#[test]\nfn ok() {}\n',
            })
            .graph(rust);

        const kitDefault = await Workspace.targetOptions(cargo.options, { graph, project: 'kit', target: 'check' });
        const kitClippy = await Workspace.targetOptions(cargo.options, { graph, project: 'kit', target: 'check', configuration: 'clippy' });
        const suiteDefault = await Workspace.targetOptions(cargo.options, { graph, project: 'suite', target: 'check' });

        expect(kitDefault.commands.map(({ args }) => args[0])).toStrictEqual(['clippy', 'doc']);
        expect(kitClippy.commands.map(({ args }) => args[0])).toStrictEqual(['clippy']);
        expect(suiteDefault.commands.map(({ args }) => args[0])).toStrictEqual(['clippy']);
    });

    it.for([
        { platform: 'darwin' as const, check: ['clippy', 'dylint', 'doc'], fix: ['clippy', 'dylint'], hasDylintInput: true },
        { platform: 'win32' as const, check: ['clippy', 'doc'], fix: ['clippy'], hasDylintInput: false },
    ])('configures dylint commands and inputs appropriately on $platform', async ({ platform, check, fix, hasDylintInput }, { workspace, onTestFinished }) => {
        vi.spyOn(process, 'platform', 'get').mockReturnValue(platform);
        onTestFinished(() => {
            vi.restoreAllMocks();
        });
        const graph = await workspace
            .install(rustPackage)
            .write({
                ...crates,
                'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[workspace.metadata.dylint]\nlibraries = [{ path = "crates/lints" }]\n',
                'crates/lints/Cargo.toml': '[package]\nname = "lints"\nedition = "2024"\npublish = false\n\n[lib]\ncrate-type = ["cdylib"]\n',
                'crates/lints/src/lib.rs': '',
            })
            .graph(rust);

        const checkOptions = await Workspace.targetOptions(cargo.options, { graph, project: 'kit', target: 'check' });
        const fixOptions = await Workspace.targetOptions(cargo.options, { graph, project: 'kit', target: 'fix' });
        const hasRuntime = (graph.nodes['kit']?.data.targets?.['check']?.inputs ?? []).some((input) => typeof input === 'object' && 'runtime' in input && input.runtime === 'cargo dylint --version');

        expect([checkOptions.commands.map(({ args }) => args[0]), fixOptions.commands.map(({ args }) => args[0]), hasRuntime]).toStrictEqual([check, fix, hasDylintInput]);
    });
});
