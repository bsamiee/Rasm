import { execFileSync, spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { dirname, join, posix, relative } from 'node:path';
import { env } from 'node:process';
import { type ProjectGraph, workspaceRoot } from '@nx/devkit';
import { createDependencies, createNodes } from '@rasm/nx-cargo';
import { refused } from '@rasm/testing/errors';
import { it, outputs, pathed, taskGraph, type Workspace } from '@rasm/testing/nx';
import { Effect, Predicate, Record, Schema, Struct } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { LoadedNxPlugin, retrieveProjectConfigurations } from 'nx/src/devkit-internals';
import { createTaskHasher } from 'nx/src/hasher/create-task-hasher';
import { createNodes as packageJsonNodes, name as packageJsonName } from 'nx/src/plugins/package-json';
import { ProjectJsonProjectsPlugin } from 'nx/src/plugins/project-json/build-nodes/project-json';
import { buildProjectGraphUsingProjectFileMap } from 'nx/src/project-graph/build-project-graph';
import type { FileMapCache } from 'nx/src/project-graph/nx-deps-cache';
import { retrieveWorkspaceFiles } from 'nx/src/project-graph/utils/retrieve-workspace-files';
import { resetWorkspaceContext } from 'nx/src/utils/workspace-context';
import { assert, describe, expect, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const cargo = { createNodes, createDependencies };
const crates = {
    'rust-toolchain.toml': readFileSync(join(workspaceRoot, 'rust-toolchain.toml'), 'utf-8'),
    'Cargo.toml': '[package]\nname = "root-app"\nversion = "0.1.0"\nedition = "2024"\n\n[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    'src/main.rs': 'fn main() {}\n',
    'crates/core-kit/Cargo.toml': '[package]\nname = "core-kit"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/core-kit/src/lib.rs': 'pub fn one() -> u32 {\n    1\n}\n',
    'crates/cli/Cargo.toml': '[package]\nname = "cli"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncore-kit = { path = "../core-kit", version = "0.1.0" }\n',
    'crates/cli/src/main.rs': 'fn main() {\n    println!("{}", core_kit::one());\n}\n',
    'crates/cli/notes/plan.md': '# plan\n',
};
const shared = {
    'rust-toolchain.toml': crates['rust-toolchain.toml'],
    'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    'crates/common/Cargo.toml': '[package]\nname = "common"\nversion = "0.1.0"\nedition = "2024"\n\n[features]\nextra = []\n',
    'crates/common/src/lib.rs': '#[cfg(feature = "extra")]\ncompile_error!("extra is on");\n\npub fn one() -> u32 {\n    1\n}\n',
    'crates/a/Cargo.toml': '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncommon = { path = "../common", version = "0.1.0" }\n',
    'crates/a/src/lib.rs': 'pub fn a() -> u32 {\n    common::one()\n}\n',
    'crates/b/Cargo.toml': '[package]\nname = "b"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncommon = { path = "../common", version = "0.1.0", features = ["extra"] }\n',
    'crates/b/src/lib.rs': 'pub fn b() -> u32 {\n    common::one()\n}\n',
};
const Listed = Schema.fromJsonString(Schema.Struct({ packages: Schema.Array(Schema.Struct({ manifest_path: Schema.String })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const hashed = (workspace: Workspace, graph: ProjectGraph, task: string) => {
    const [project = '', target = ''] = task.split(':');
    const tasks = taskGraph(graph, [project], [target]);
    const found = tasks.tasks[task];
    assert(found !== undefined, `${task} is a task of the graph`);
    return createTaskHasher(graph, readNxJson(workspace.root)).hashTask(found, tasks, env);
};

const built = async (root: string, cache: FileMapCache | null) => {
    resetWorkspaceContext();
    const plugin = new LoadedNxPlugin({ name: 'plugin-under-test', ...cargo }, { plugin: 'plugin-under-test' });
    const defaults = [new LoadedNxPlugin({ name: packageJsonName, createNodes: packageJsonNodes }, { plugin: packageJsonName }), new LoadedNxPlugin(ProjectJsonProjectsPlugin, { plugin: ProjectJsonProjectsPlugin.name })];
    const read = await retrieveProjectConfigurations({ specifiedPlugins: [plugin], defaultPlugins: defaults }, root, readNxJson(root));
    const { fileMap, rustReferences } = await retrieveWorkspaceFiles(root, read.projectRootMap);
    return buildProjectGraphUsingProjectFileMap(read.projects, read.externalNodes, fileMap, rustReferences, cache, [plugin], read.sourceMaps);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('inferred projects', () => {
    it('infers one project per package cargo metadata lists, rooted at the folder of its manifest', async ({ workspace }) => {
        const graph = await workspace.write(crates).graph(cargo);

        const { packages } = await Effect.runPromise(Schema.decodeEffect(Listed)(execFileSync(...workspace.spawned('cargo', ['metadata', '--no-deps', '--format-version', '1'], { encoding: 'utf-8' }))));
        expect(
            Object.values(graph.nodes)
                .map(({ data }) => data.root)
                .toSorted(),
        ).toStrictEqual(packages.map(({ manifest_path }) => relative(workspace.root, dirname(manifest_path)) || '.').toSorted());
    });

    it('refuses a member manifest cargo cannot parse, naming its file and line', async ({ workspace }) => {
        const pending = workspace.write({ ...crates, 'crates/broken/Cargo.toml': '[package\nname = ' }).graph(cargo);

        await expect(pending).rejects.toSatisfy(refused(/crates\/broken\/Cargo\.toml:1:\d+/u));
    });

    it('reads a nested Cargo workspace under the configuration layers of its own folder, as its tasks load them', async ({ workspace }) => {
        const graph = await workspace.write({ 'ws/.cargo/config.toml': '[build]\ntarget-dir = "out"\n', 'ws/Cargo.toml': '[package]\nname = "nested"\nversion = "0.1.0"\nedition = "2024"\n', 'ws/src/main.rs': 'fn main() {}\n' }).graph(cargo);

        expect(outputs(graph, 'nested', 'build--cargo')).toStrictEqual(['ws/out/debug/nested']);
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
        const before = await built(workspace.root, null);

        workspace.write({ 'Cargo.toml': `${crates['Cargo.toml']}\n[workspace.dependencies]\nselection = { package = "replacement", path = "crates/replacement" }\n` });
        const after = await built(workspace.root, before.projectFileMapCache);

        expect([before, after].map(({ projectGraph }) => projectGraph.dependencies['cli']?.map(Struct.get('target')).toSorted())).toStrictEqual([['core_kit'], ['replacement']]);
    });

    it('hashes in check each input a package.json target row states for a tool target of the crate', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...crates,
                'package.json': '{ "name": "repo", "private": true, "workspaces": ["crates/*"] }',
                '.config/nextest.toml': '[profile.default]\nfail-fast = false\n',
                'deny.toml': '[bans]\nmultiple-versions = "deny"\n',
                'crates/cli/package.json': '{ "name": "cli", "nx": { "targets": { "check--clippy": { "inputs": ["default", "{projectRoot}/lints/**/*"] } } } }',
            })
            .graph(cargo);

        expect(graph.nodes['cli']?.data.targets?.['check']?.inputs).toContain('{projectRoot}/lints/**/*');
    });

    it('retains Cargo inputs alongside the project default from an Nx workspace outside the working directory', async ({ workspace }) => {
        workspace.write(Record.mapKeys({ ...crates, 'crates/cli/project.json': '{ "namedInputs": { "default": ["{projectRoot}/lints/**/*"] } }' }, (file) => posix.join('elsewhere', file)));

        const { projectGraph } = await built(join(workspace.root, 'elsewhere'), null);

        const project = projectGraph.nodes['cli']?.data;
        expect(project?.targets?.['build--cargo']?.inputs).toContain('cargo');
        expect(project?.namedInputs?.['cargo']).toStrictEqual(expect.arrayContaining(['{projectRoot}/lints/**/*', '{workspaceRoot}/Cargo.lock']));
    });
});

describe('task hashes', () => {
    it.for([
        { case: 'the source of a crate it depends on', edited: { 'crates/core-kit/src/lib.rs': 'pub fn one() -> u32 {\n    2 - 1\n}\n' }, changes: true },
        { case: 'a note in its folder rustc never reads', edited: { 'crates/cli/notes/plan.md': '# plan, revised\n' }, changes: false },
    ])('changes the build hash of a crate ($changes) after an edit to $case', async ({ edited, changes }, { workspace }) => {
        const before = await hashed(workspace, await workspace.write(crates).graph(cargo), 'cli:build--cargo');

        const after = await hashed(workspace, await workspace.write(edited).graph(cargo), 'cli:build--cargo');

        expect(before.value === after.value).toBe(!changes);
    });

    it.for([
        { case: 'workspace unification under its unstable gate', written: { '.cargo/config.toml': '[unstable]\nfeature-unification = true\n\n[resolver]\nfeature-unification = "workspace"\n' }, stated: {}, unified: true },
        { case: 'workspace unification from the environment over a selected row', written: { '.cargo/config.toml': '[unstable]\nfeature-unification = true\n\n[resolver]\nfeature-unification = "selected"\n' }, stated: { CARGO_RESOLVER_FEATURE_UNIFICATION: 'workspace' }, unified: true },
        { case: 'a workspace row cargo ignores without its unstable gate', written: { '.cargo/config.toml': '[resolver]\nfeature-unification = "workspace"\n' }, stated: {}, unified: false },
    ])('changes the hash of a crate ($unified) when a member it never reaches drops a feature of their shared dependency, under $case', async ({ written, stated, unified }, { workspace, onTestFinished }) => {
        Object.entries(stated).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const compiles = () => spawnSync(...workspace.spawned('cargo', ['check', '--package', 'a', '--quiet'])).status === 0;
        workspace.write({ ...shared, ...written });
        const compiled = compiles();
        const before = await hashed(workspace, await workspace.graph(cargo), 'a:check--clippy');
        workspace.write({ 'crates/b/Cargo.toml': '[package]\nname = "b"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ncommon = { path = "../common", version = "0.1.0" }\n' });
        const recompiled = compiles();

        const after = await hashed(workspace, await workspace.graph(cargo), 'a:check--clippy');

        expect([compiled !== recompiled, before.value !== after.value]).toStrictEqual([unified, unified]);
    });

    it.for([
        { case: 'an [env] row alone', row: '{ value = ".config", relative = true }', stated: {}, read: '.config/clippy.toml', skipped: 'other/clippy.toml' },
        { case: 'a process variable over an [env] row', row: '{ value = ".config", relative = true }', stated: { CLIPPY_CONF_DIR: 'other' }, read: 'other/clippy.toml', skipped: '.config/clippy.toml' },
        { case: 'a forced [env] row over a process variable', row: '{ value = ".config", relative = true, force = true }', stated: { CLIPPY_CONF_DIR: 'other' }, read: '.config/clippy.toml', skipped: 'other/clippy.toml' },
    ])('changes the clippy hash of a crate after an edit to the clippy.toml clippy reads alone, under $case', async ({ row, stated, read, skipped }, { workspace, onTestFinished }) => {
        Object.entries(stated).forEach(([name, value]) => {
            vi.stubEnv(name, value);
        });
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });
        const before = await hashed(workspace, await workspace.write({ ...crates, '.cargo/config.toml': `[env]\nCLIPPY_CONF_DIR = ${row}\n`, '.config/clippy.toml': 'too-many-arguments-threshold = 7\n', 'other/clippy.toml': 'too-many-arguments-threshold = 7\n' }).graph(cargo), 'cli:check--clippy');
        const unread = await hashed(workspace, await workspace.write({ [skipped]: 'too-many-arguments-threshold = 1\n' }).graph(cargo), 'cli:check--clippy');

        const edited = await hashed(workspace, await workspace.write({ [read]: 'too-many-arguments-threshold = 1\n' }).graph(cargo), 'cli:check--clippy');

        expect([unread.value === before.value, edited.value === unread.value]).toStrictEqual([true, false]);
    });

    it('lists the clippy.toml a relative process CLIPPY_CONF_DIR names from the root of the nested Cargo workspace clippy runs in', async ({ workspace, onTestFinished }) => {
        vi.stubEnv('CLIPPY_CONF_DIR', 'other');
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });

        const graph = await workspace
            .write({
                'other/clippy.toml': 'too-many-arguments-threshold = 7\n',
                'ws/Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
                'ws/other/clippy.toml': 'too-many-arguments-threshold = 1\n',
                'ws/crates/c/Cargo.toml': '[package]\nname = "c"\nversion = "0.1.0"\nedition = "2024"\n',
                'ws/crates/c/src/lib.rs': 'pub fn two(a: u32, b: u32) -> u32 {\n    a + b\n}\n',
                'ws/crates/c/other/clippy.toml': 'too-many-arguments-threshold = 7\n',
            })
            .graph(cargo);

        expect(graph.nodes['c']?.data.targets?.['check--clippy']?.inputs?.filter((input) => Predicate.isString(input) && input.endsWith('clippy.toml'))).toStrictEqual(['{workspaceRoot}/ws/other/clippy.toml']);
    });

    it('changes the clippy hash of a crate after an edit under an input its [package.metadata.nx] targets table states, and infers a crate stating none as it did without the table', async ({ workspace }) => {
        const plain = await workspace.write({ ...crates, 'tools/lock/state.txt': 'one\n' }).graph(cargo);
        const stating = await workspace.write({ 'crates/cli/Cargo.toml': `${crates['crates/cli/Cargo.toml']}\n[package.metadata.nx.targets.check--clippy]\ninputs = ["...", "{workspaceRoot}/tools/lock/**/*"]\n` }).graph(cargo);
        const before = await hashed(workspace, stating, 'cli:check--clippy');

        const after = await hashed(workspace, await workspace.write({ 'tools/lock/state.txt': 'two\n' }).graph(cargo), 'cli:check--clippy');

        expect([before.value === after.value, stating.nodes['core_kit']?.data]).toStrictEqual([false, plain.nodes['core_kit']?.data]);
    });

    it.for([
        { case: 'the lock cargo deny reads', edited: { 'Cargo.lock': '# This file is automatically @generated by Cargo.\n# It is not intended for manual editing.\nversion = 3\n' }, changes: true },
        { case: 'a Cargo configuration patching the graph cargo metadata reports', edited: { '.cargo/config.toml': '[patch.crates-io]\ncore-kit = { path = "crates/core-kit" }\n' }, changes: true },
        { case: 'the source of a crate', edited: { 'crates/core-kit/src/lib.rs': 'pub fn one() -> u32 {\n    2 - 1\n}\n' }, changes: false },
    ])('caches the advisories check and changes its hash ($changes) after an edit to $case', async ({ edited, changes }, { workspace }) => {
        const audited = { ...crates, 'deny.toml': '[advisories]\n\n[bans]\nmultiple-versions = "deny"\n', '.cargo/config.toml': '[build]\nfingerprint = "content"\n', 'Cargo.lock': '# This file is automatically @generated by Cargo.\n# It is not intended for manual editing.\nversion = 4\n' };
        const graph = await workspace.write(audited).graph(cargo);
        const before = await hashed(workspace, graph, 'root_app:check--cargo-deny-advisories');

        const after = await hashed(workspace, await workspace.write(edited).graph(cargo), 'root_app:check--cargo-deny-advisories');

        expect([graph.nodes['root_app']?.data.targets?.['check--cargo-deny-advisories']?.cache, before.value === after.value]).toStrictEqual([true, !changes]);
    });
});

describe('stored readings', () => {
    it('serves the stored reading while nothing cargo reads changes, with cargo gone from PATH', async ({ workspace }) => {
        await workspace.write(crates).graph(cargo);
        pathed(join(workspace.root, '.bin'), {});

        const graph = await workspace.graph(cargo);

        expect(graph.nodes['cli']?.data.targets).toHaveProperty('build--cargo');
    });

    it.for([
        { case: 'a binary source joins its layout', edited: { 'crates/core-kit/src/bin/report.rs': 'fn main() {\n    println!("{}", core_kit::one());\n}\n' }, target: 'install--cargo', held: [false, true] },
        { case: 'its manifest changes', edited: { 'crates/core-kit/Cargo.toml': '[package]\nname = "core-kit"\nversion = "0.1.0"\nedition = "2024"\npublish = false\n' }, target: 'nx-release-publish', held: [true, false] },
    ])('reads the crate again once $case', async ({ edited, target, held }, { workspace }) => {
        const before = await workspace.write(crates).graph(cargo);
        workspace.write(edited);

        const after = await workspace.graph(cargo);

        expect([before, after].map(({ nodes }) => [Object.hasOwn(nodes, 'core_kit'), target in (nodes['core_kit']?.data.targets ?? {})])).toStrictEqual(held.map((holds) => [true, holds]));
    });

    it('reads the workspace again once CARGO_TARGET_DIR names another target folder, no file changing', async ({ workspace, onTestFinished }) => {
        await workspace.write(crates).graph(cargo);
        vi.stubEnv('CARGO_TARGET_DIR', join(workspace.root, 'elsewhere'));
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });

        const graph = await workspace.graph(cargo);

        expect(outputs(graph, 'cli', 'build--cargo')).toStrictEqual(['elsewhere/debug/cli']);
    });

    it('reads the workspace again once CLIPPY_CONF_DIR names another clippy folder over an unforced [env] row, no file changing', async ({ workspace, onTestFinished }) => {
        await workspace.write({ ...crates, '.cargo/config.toml': '[env]\nCLIPPY_CONF_DIR = { value = ".config", relative = true }\n', '.config/clippy.toml': 'too-many-arguments-threshold = 7\n', 'other/clippy.toml': 'too-many-arguments-threshold = 1\n' }).graph(cargo);
        vi.stubEnv('CLIPPY_CONF_DIR', 'other');
        onTestFinished(() => {
            vi.unstubAllEnvs();
        });

        const graph = await workspace.graph(cargo);

        expect(graph.nodes['cli']?.data.targets?.['check--clippy']?.inputs).toContain('{workspaceRoot}/other/clippy.toml');
    });

    it('reads the workspace again once a Cargo configuration names a build target, no manifest changing', async ({ workspace }) => {
        await workspace.write(crates).graph(cargo);
        const host = execFileSync(...workspace.spawned('rustc', ['--print', 'host-tuple'], { encoding: 'utf-8' })).trim();
        workspace.write({ '.cargo/config.toml': `[build]\ntarget = "${host}"\n` });

        const graph = await workspace.graph(cargo);

        expect(outputs(graph, 'cli', 'build--cargo')).toStrictEqual([`target/${host}/debug/cli`]);
    });
});
