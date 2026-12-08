import { execFileSync } from 'node:child_process';
import { existsSync, globSync } from 'node:fs';
import { join } from 'node:path';
import rust from '@rasm/nx-rust';
import { cargo } from '@rasm/nx-rust/executors/cargo';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Array } from 'effect';
import { describe, expect } from 'vitest';
import { rustPackage, toolchain } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crates = {
    ...toolchain,
    'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    'crates/core-kit/Cargo.toml': '[package]\nname = "core-kit"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/core-kit/src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n',
    'crates/cli/Cargo.toml': '[package]\nname = "cli"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncore-kit = { path = "../core-kit", version = "0.1.0" }\n',
    'crates/cli/src/main.rs': 'fn main() {\n    println!("{}", core_kit::one());\n}\n',
};

const WITH_DIST = '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[profile.dist]\ninherits = "release"\npanic = "abort"\n';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('build', () => {
    it.for([
        { layout: 'the host layout', written: () => ({}), folder: () => 'target/debug' },
        { layout: 'the folder of the target build.target names', written: (host: string) => ({ '.cargo/config.toml': `[build]\ntarget = "${host}"\n` }), folder: (host: string) => `target/${host}/debug` },
    ])('declares the binary cargo uplifts in $layout as its one output, which the build writes, writing nothing outside the target folder', async ({ written, folder }, { workspace }) => {
        const host = execFileSync(...workspace.install(rustPackage).write(crates).spawned('rustc', ['--print', 'host-tuple'], { encoding: 'utf-8' })).trim();
        const graph = await workspace.write(written(host)).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const before = globSync('**', { cwd: workspace.root });

        const { success } = await workspace.execute(cargo, { graph, project: 'cli', target: 'build' });

        expect(success).toBe(true);
        expect(Workspace.outputs({ graph, project: 'cli', target: 'build' })).toStrictEqual([`${folder(host)}/cli`]);
        expect(existsSync(join(workspace.root, folder(host), 'cli'))).toBe(true);
        expect(Array.difference(globSync('**', { cwd: workspace.root }), before).filter((file) => !file.startsWith('target'))).toStrictEqual([]);
    });

    it('maps -c release on binaries to --profile dist when the workspace defines profile.dist, keeping --profile release on libraries', async ({ workspace }) => {
        const graph = await workspace
            .install(rustPackage)
            .write({ ...crates, 'Cargo.toml': WITH_DIST })
            .graph(rust);

        const cliRelease = await Workspace.targetOptions(cargo.options, { graph, project: 'cli', target: 'build', configuration: 'release' });
        const libRelease = await Workspace.targetOptions(cargo.options, { graph, project: 'core_kit', target: 'build', configuration: 'release' });

        expect(cliRelease.commands[0].args).toContain('dist');
        expect(Workspace.outputs({ graph, project: 'cli', target: 'build', configuration: 'release' })).toStrictEqual(['target/dist/cli']);
        expect(libRelease.commands[0].args).toContain('release');
    });
});
