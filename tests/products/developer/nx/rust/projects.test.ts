import { execFileSync, spawnSync } from 'node:child_process';
import { dirname, join, relative } from 'node:path';
import rust from '@rasm/nx-rust';
import { refused } from '@rasm/testing/errors';
import { it } from '@rasm/testing/nx';
import { Workspace } from '@rasm/testing/workspace';
import { Effect, Predicate, Record, Schema, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';
import { shared, toolchain } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const crates = {
    ...toolchain,
    'Cargo.toml': '[package]\nname = "root-app"\nversion = "0.1.0"\nedition = "2024"\n\n[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    'src/main.rs': 'fn main() {}\n',
    'crates/core-kit/Cargo.toml': '[package]\nname = "core-kit"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/core-kit/src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n',
    'crates/cli/Cargo.toml': '[package]\nname = "cli"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncore-kit = { path = "../core-kit", version = "0.1.0" }\n',
    'crates/cli/src/main.rs': 'fn main() {\n    println!("{}", core_kit::one());\n}\n',
    'crates/cli/notes/plan.md': '# plan\n',
};
const Listed = Schema.fromJsonString(Schema.Struct({ packages: Schema.Array(Schema.Struct({ manifest_path: Schema.String })) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('inferred projects', () => {
    it('infers one project per package cargo metadata lists, rooted at the folder of its manifest', async ({ workspace }) => {
        const graph = await workspace.write(crates).graph(rust);

        const { packages } = await Effect.runPromise(Schema.decodeEffect(Listed)(execFileSync(...workspace.spawned('cargo', ['metadata', '--no-deps', '--format-version', '1'], { encoding: 'utf-8' }))));

        expect(
            Record.values(graph.nodes)
                .map(({ data }) => data.root)
                .toSorted(),
        ).toStrictEqual(packages.map(({ manifest_path }) => relative(workspace.root, dirname(manifest_path)) || '.').toSorted());
    });

    it('refuses a member manifest cargo cannot parse, naming its file and line', async ({ workspace }) => {
        const pending = workspace.write({ ...crates, 'crates/broken/Cargo.toml': '[package\nname = ' }).graph(rust);

        await expect(pending).rejects.toSatisfy(refused(/crates\/broken\/Cargo\.toml:1:\d+/u));
    });

    it('reads a nested Cargo workspace under the configuration layers of its own folder, as its tasks load them', async ({ workspace }) => {
        const graph = await workspace.write({ 'ws/.cargo/config.toml': '[build]\ntarget-dir = "out"\n', 'ws/Cargo.toml': '[package]\nname = "nested"\nversion = "0.1.0"\nedition = "2024"\n', 'ws/src/main.rs': 'fn main() {}\n' }).graph(rust);

        expect(Workspace.outputs({ graph, project: 'nested', target: 'build' })).toStrictEqual(['ws/out/debug/nested']);
    });

    it('replaces a cached dependency when only the workspace manifest remaps its inherited alias', async ({ workspace }) => {
        workspace.write({
            ...crates,
            'Cargo.toml': `${crates['Cargo.toml']}\n[workspace.dependencies]\nselection = { package = "core-kit", path = "crates/core-kit" }\n`,
            'crates/cli/Cargo.toml': '[package]\nname = "cli"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\nselection.workspace = true\n',
            'crates/cli/src/main.rs': 'fn main() { selection::one(); }\n',
            'crates/replacement/Cargo.toml': '[package]\nname = "replacement"\nversion = "0.1.0"\nedition = "2024"\n',
            'crates/replacement/src/lib.rs': 'pub fn one() -> u32 { 1 }\n',
        });
        const before = await workspace.built(rust);

        workspace.write({ 'Cargo.toml': `${crates['Cargo.toml']}\n[workspace.dependencies]\nselection = { package = "replacement", path = "crates/replacement" }\n` });
        const after = await workspace.built(rust, undefined, before.projectFileMapCache);

        expect([before, after].map(({ projectGraph }) => projectGraph.dependencies['cli']?.map(Struct.get('target')).toSorted())).toStrictEqual([['core_kit'], ['replacement']]);
    });

    it.for([
        { case: 'infers it', written: { 'crates/cli/fixture/project.json': '{ "name": "Cli.Fixture" }' }, targets: ['Cli.Fixture', 'core_kit'] },
        { case: 'infers none', written: {}, targets: ['core_kit'] },
    ])('links a crate to an implicit dependency no Cargo package could name while another plugin $case', async ({ written, targets }, { workspace }) => {
        const graph = await workspace.write({ ...crates, 'crates/cli/Cargo.toml': `${crates['crates/cli/Cargo.toml']}\n[package.metadata.nx]\nimplicitDependencies = ["Cli.Fixture"]\n`, ...written }).graph(rust);

        expect(graph.dependencies['cli']?.map(Struct.get('target')).toSorted()).toStrictEqual(targets);
    });

    it('refuses an implicit dependency a Cargo package could name when no project carries it', async ({ workspace }) => {
        const pending = workspace.write({ ...crates, 'crates/cli/Cargo.toml': `${crates['crates/cli/Cargo.toml']}\n[package.metadata.nx]\nimplicitDependencies = ["core_kti"]\n` }).graph(rust);

        await expect(pending).rejects.toSatisfy(refused(/non-existent project\(s\):\s+cli\s+core_kti/u));
    });

    it('emits zero technology:* or os:* tags, maps platforms to metadata.platforms, emits bare release only when versioned, and honors *TargetName overrides', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...toolchain,
                'package.json': '{ "name": "repo", "private": true, "nx": {} }',
                'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[workspace.metadata.cargo-shear]\nignored = []\n\n[workspace.metadata.dylint]\nlibraries = [{ path = "crates/lints" }]\n',
                'deny.toml': '[bans]\nmultiple-versions = "deny"\n',
                'crates/lints/Cargo.toml': '[package]\nname = "lints"\nedition = "2024"\npublish = false\n\n[lib]\ncrate-type = ["cdylib"]\n',
                'crates/lints/src/lib.rs': '',
                'crates/suite/Cargo.toml': '[package]\nname = "suite"\nedition = "2024"\npublish = false\n\n[package.metadata.nx]\nplatforms = ["darwin"]\n',
                'crates/suite/src/lib.rs': '',
                'crates/app/Cargo.toml': '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\n',
                'crates/app/src/main.rs': 'fn main() {}\n',
            })
            .graph(rust, { buildTargetName: 'compile', checkTargetName: 'lint', checkRustTargetName: 'audit--rust', upgradeCargoTargetName: 'bump--cargo' });

        const app = graph.nodes['app']?.data;
        const suite = graph.nodes['suite']?.data;
        const root = graph.nodes['repo']?.data;

        expect(app).toMatchObject({ tags: ['release'], metadata: { technologies: ['rust'] }, targets: { compile: {}, lint: {} } });
        expect([suite?.tags, suite?.release, suite?.metadata]).toStrictEqual([[], undefined, { technologies: ['rust'], platforms: ['darwin'] }]);
        expect(root?.targets).toMatchObject({
            'audit--rust': {
                executor: '@rasm/nx:run',
                configurations: { advisories: { commands: [['cargo', 'deny', '--locked', '--workspace', 'check', '--deny', 'warnings', 'advisories']] } },
            },
            fix: { executor: '@rasm/nx:run' },
            'bump--cargo': { executor: '@rasm/nx-rust:upgrade', options: { cwd: '.', dylint: true } },
            clean: {
                executor: '@rasm/nx:clean',
                options: { cacheFolders: [{ variable: 'DYLINT_DRIVER_PATH', home: '.dylint_drivers' }] },
                configurations: { cache: { cache: true } },
            },
        });
    });
});

describe('task hashes', () => {
    it.for([
        { case: 'the source of a crate it depends on', edited: { 'crates/core-kit/src/lib.rs': 'pub fn one() -> u32 {\n    2 - 1\n}\n' }, changes: true },
        { case: 'a note in its folder rustc never reads', edited: { 'crates/cli/notes/plan.md': '# plan, revised\n' }, changes: false },
    ])('changes the build hash of a crate ($changes) after an edit to $case', async ({ edited, changes }, { workspace }) => {
        const before = await workspace.hashed({ graph: await workspace.write(crates).graph(rust), project: 'cli', target: 'build' });

        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(rust), project: 'cli', target: 'build' });

        expect(before === after).toBe(!changes);
    });

    it.for([
        { case: 'workspace unification under its unstable gate', written: { '.cargo/config.toml': '[unstable]\nfeature-unification = true\n\n[resolver]\nfeature-unification = "workspace"\n' }, stated: {}, unified: true },
        { case: 'workspace unification from the environment over a selected row', written: { '.cargo/config.toml': '[unstable]\nfeature-unification = true\n\n[resolver]\nfeature-unification = "selected"\n' }, stated: { CARGO_RESOLVER_FEATURE_UNIFICATION: 'workspace' }, unified: true },
        { case: 'a workspace row cargo ignores without its unstable gate', written: { '.cargo/config.toml': '[resolver]\nfeature-unification = "workspace"\n' }, stated: {}, unified: false },
    ])('changes the hash of a crate ($unified) when a member it never reaches drops a feature of their shared dependency, under $case', async ({ written, stated, unified }, { workspace }) => {
        Record.toEntries(stated).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });
        const compiles = () => spawnSync(...workspace.spawned('cargo', ['check', '--package', 'a', '--quiet'])).status === 0;
        workspace.write({ ...shared, ...written });
        const compiled = compiles();
        const before = await workspace.hashed({ graph: await workspace.graph(rust), project: 'a', target: 'check' });
        workspace.write({ 'crates/b/Cargo.toml': '[package]\nname = "b"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncommon = { path = "../common", version = "0.1.0" }\n' });
        const recompiled = compiles();

        const after = await workspace.hashed({ graph: await workspace.graph(rust), project: 'a', target: 'check' });

        expect([compiled !== recompiled, before !== after]).toStrictEqual([unified, unified]);
    });

    it.for([
        { case: 'an [env] row alone', row: '{ value = ".config", relative = true }', stated: {}, read: '.config/clippy.toml', skipped: 'other/clippy.toml' },
        { case: 'a process variable over an [env] row', row: '{ value = ".config", relative = true }', stated: { CLIPPY_CONF_DIR: 'other' }, read: 'other/clippy.toml', skipped: '.config/clippy.toml' },
        { case: 'a forced [env] row over a process variable', row: '{ value = ".config", relative = true, force = true }', stated: { CLIPPY_CONF_DIR: 'other' }, read: '.config/clippy.toml', skipped: 'other/clippy.toml' },
    ])('changes the check hash of a crate after an edit to the clippy.toml clippy reads alone, under $case', async ({ row, stated, read, skipped }, { workspace }) => {
        Record.toEntries(stated).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });
        const before = await workspace.hashed({ graph: await workspace.write({ ...crates, '.cargo/config.toml': `[env]\nCLIPPY_CONF_DIR = ${row}\n`, '.config/clippy.toml': 'too-many-arguments-threshold = 7\n', 'other/clippy.toml': 'too-many-arguments-threshold = 7\n' }).graph(rust), project: 'cli', target: 'check' });
        const unread = await workspace.hashed({ graph: await workspace.write({ [skipped]: 'too-many-arguments-threshold = 1\n' }).graph(rust), project: 'cli', target: 'check' });

        const edited = await workspace.hashed({ graph: await workspace.write({ [read]: 'too-many-arguments-threshold = 1\n' }).graph(rust), project: 'cli', target: 'check' });

        expect([unread === before, edited === unread]).toStrictEqual([true, false]);
    });

    it('lists the clippy.toml a relative process CLIPPY_CONF_DIR names from the root of the nested Cargo workspace clippy runs in', async ({ workspace }) => {
        vi.stubEnv('CLIPPY_CONF_DIR', 'other');

        const graph = await workspace
            .write({
                'other/clippy.toml': 'too-many-arguments-threshold = 7\n',
                'ws/Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
                'ws/other/clippy.toml': 'too-many-arguments-threshold = 1\n',
                'ws/crates/c/Cargo.toml': '[package]\nname = "c"\nversion = "0.1.0"\nedition = "2024"\n',
                'ws/crates/c/src/lib.rs': 'pub fn two(a: u32, b: u32) -> u32 {\n    a + b\n}\n',
                'ws/crates/c/other/clippy.toml': 'too-many-arguments-threshold = 7\n',
            })
            .graph(rust);

        expect(graph.nodes['c']?.data.targets?.['check']?.inputs?.filter((input) => Predicate.isString(input) && input.endsWith('clippy.toml'))).toStrictEqual(['{workspaceRoot}/ws/other/clippy.toml']);
    });

    it('changes the check hash of a crate after an edit under an input its [package.metadata.nx] targets table states, and infers a crate stating none as it did without the table', async ({ workspace }) => {
        const plain = await workspace.write({ ...crates, 'tools/lock/state.txt': 'one\n' }).graph(rust);
        const stating = await workspace.write({ 'crates/cli/Cargo.toml': `${crates['crates/cli/Cargo.toml']}\n[package.metadata.nx.targets.check]\ninputs = ["...", "{workspaceRoot}/tools/lock/**/*"]\n` }).graph(rust);
        const before = await workspace.hashed({ graph: stating, project: 'cli', target: 'check' });

        const after = await workspace.hashed({ graph: await workspace.write({ 'tools/lock/state.txt': 'two\n' }).graph(rust), project: 'cli', target: 'check' });

        expect([before === after, stating.nodes['core_kit']?.data]).toStrictEqual([false, plain.nodes['core_kit']?.data]);
    });

    it.for([
        { case: 'the lock cargo deny reads', edited: { 'Cargo.lock': '# This file is automatically @generated by Cargo.\n# It is not intended for manual editing.\nversion = 3\n' }, changes: true },
        { case: 'a Cargo configuration patching the graph cargo metadata reports', edited: { '.cargo/config.toml': '[patch.crates-io]\ncore-kit = { path = "crates/core-kit" }\n' }, changes: true },
        { case: 'the source of a crate', edited: { 'crates/core-kit/src/lib.rs': 'pub fn one() -> u32 {\n    2 - 1\n}\n' }, changes: false },
    ])('caches the advisories check and changes its hash ($changes) after an edit to $case', async ({ edited, changes }, { workspace }) => {
        const audited = { ...crates, 'deny.toml': '[bans]\nmultiple-versions = "deny"\n', '.cargo/config.toml': '[build]\nfingerprint = "content"\n', 'Cargo.lock': '# This file is automatically @generated by Cargo.\n# It is not intended for manual editing.\nversion = 4\n' };
        const graph = await workspace.write(audited).graph(rust);
        const before = await workspace.hashed({ graph, project: 'root_app', target: 'check--rust', configuration: 'advisories' });

        const after = await workspace.hashed({ graph: await workspace.write(edited).graph(rust), project: 'root_app', target: 'check--rust', configuration: 'advisories' });

        expect([graph.nodes['root_app']?.data.targets?.['check--rust']?.cache, before === after]).toStrictEqual([true, !changes]);
    });
});

describe('stored readings', () => {
    it('serves the stored reading while nothing cargo reads changes, with cargo gone from PATH', async ({ workspace }) => {
        await workspace.write(crates).graph(rust);
        Workspace.replacePath(join(workspace.root, '.bin'), {});

        const graph = await workspace.graph(rust);

        expect(graph.nodes['cli']?.data.targets).toHaveProperty('build');
    });

    it.for([
        { case: 'a binary source joins its layout', edited: { 'crates/core-kit/src/bin/report.rs': 'fn main() {\n    println!("{}", core_kit::one());\n}\n' }, target: 'install', held: [false, true] },
        { case: 'its manifest changes', edited: { 'crates/core-kit/Cargo.toml': '[package]\nname = "core-kit"\nversion = "0.1.0"\nedition = "2024"\npublish = false\n' }, target: 'nx-release-publish', held: [true, false] },
    ])('reads the crate again once $case', async ({ edited, target, held }, { workspace }) => {
        const before = await workspace.write(crates).graph(rust);
        workspace.write(edited);

        const after = await workspace.graph(rust);

        expect([before, after].map(({ nodes }) => [Record.has(nodes, 'core_kit'), target in (nodes['core_kit']?.data.targets ?? {})])).toStrictEqual(held.map((holds) => [true, holds]));
    });

    it('reads the workspace again once CARGO_TARGET_DIR names another target folder, no file changing', async ({ workspace }) => {
        await workspace.write(crates).graph(rust);
        vi.stubEnv('CARGO_TARGET_DIR', join(workspace.root, 'elsewhere'));

        const graph = await workspace.graph(rust);

        expect(Workspace.outputs({ graph, project: 'cli', target: 'build' })).toStrictEqual(['elsewhere/debug/cli']);
    });

    it('reads the workspace again once CLIPPY_CONF_DIR names another clippy folder over an unforced [env] row, no file changing', async ({ workspace }) => {
        await workspace.write({ ...crates, '.cargo/config.toml': '[env]\nCLIPPY_CONF_DIR = { value = ".config", relative = true }\n', '.config/clippy.toml': 'too-many-arguments-threshold = 7\n', 'other/clippy.toml': 'too-many-arguments-threshold = 1\n' }).graph(rust);
        vi.stubEnv('CLIPPY_CONF_DIR', 'other');

        const graph = await workspace.graph(rust);

        expect(graph.nodes['cli']?.data.targets?.['check']?.inputs).toContain('{workspaceRoot}/other/clippy.toml');
    });

    it('reads the workspace again once a Cargo configuration names a build target, no manifest changing', async ({ workspace }) => {
        await workspace.write(crates).graph(rust);
        const host = execFileSync(...workspace.spawned('rustc', ['--print', 'host-tuple'], { encoding: 'utf-8' })).trim();
        workspace.write({ '.cargo/config.toml': `[build]\ntarget = "${host}"\n` });

        const graph = await workspace.graph(rust);

        expect(Workspace.outputs({ graph, project: 'cli', target: 'build' })).toStrictEqual([`target/${host}/debug/cli`]);
    });

    it('ignores empty CLIPPY_CONF_DIR and CARGO_BUILD_TARGET environment variables instead of shadowing cargo config', async ({ workspace }) => {
        vi.stubEnv('CLIPPY_CONF_DIR', '');
        vi.stubEnv('CARGO_BUILD_TARGET', '');

        const graph = await workspace.write({ ...crates, '.cargo/config.toml': '[env]\nCLIPPY_CONF_DIR = { value = ".config", relative = true }\n', '.config/clippy.toml': 'too-many-arguments-threshold = 7\n' }).graph(rust);

        expect(graph.nodes['cli']?.data.targets?.['check']?.inputs).toContain('{workspaceRoot}/.config/clippy.toml');
        expect(Workspace.outputs({ graph, project: 'cli', target: 'build' })).toStrictEqual(['target/debug/cli']);
    });
});
