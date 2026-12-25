import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, relative } from 'node:path';
import process from 'node:process';
import rust from '@rasm/nx-rust';
import { cargoExecutor } from '@rasm/nx-rust/executors/cargo/executor';
import { installExecutor } from '@rasm/nx-rust/executors/install/executor';
import { releasePublishExecutor } from '@rasm/nx/executors/release-publish/executor';
import { upgradeExecutor } from '@rasm/nx/executors/upgrade/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cargo-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMetadata = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ target_directory: Schema.String })));

const decodeUnits = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ units: Schema.Array(Schema.Struct({ platform: Schema.NullOr(Schema.String) })) })));

const recorded = (root: string) => readFileSync(join(root, 'cargo.txt'), 'utf-8').trim().split('\n');

// --- [FIXTURES] ------------------------------------------------------------------------

const WORKSPACE = '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n';
const ONE = 'pub fn one() -> u32 {\n    1\n}\n';
const PACKAGES = { kit: { files: { 'src/lib.rs': ONE } }, app: { manifest: '\n[dependencies]\nkit = { path = "../kit", version = "0.1.0" }\n', files: { 'src/main.rs': 'fn main() {\n    println!("{} {}", kit::one(), if cfg!(panic = "abort") { "abort" } else { "unwind" });\n}\n' } } };
const LINTS = { lints: { manifest: 'publish = false\n\n[lib]\ncrate-type = ["cdylib"]\n', files: { 'src/lib.rs': '' } } };
const LINTED = `${WORKSPACE}\n[workspace.metadata.dylint]\nlibraries = [{ path = "crates/lints" }]\n`;
const NEXTEST = { '.config/nextest.toml': '[profile.default]\nfail-fast = false\n' };
const RECORDING = { cargo: 'case "$*" in *" config get "*) PATH="${PATH#"${0%/*}":}"; exec cargo "$@" ;; esac\necho "$*" >> "${0%/*}/../cargo.txt"' };

// --- [TESTS] ---------------------------------------------------------------------------

describe('inference', () => {
    test.for([
        { change: 'a binary source joins a library', files: { 'crates/kit/src/bin/report.rs': 'fn main() {}\n' }, target: 'install', inferred: [false, true] },
        { change: 'its manifest turns publishing off', files: { 'crates/kit/Cargo.toml': '[package]\nname = "kit"\nversion = "0.1.0"\nedition = "2024"\npublish = false\n' }, target: 'nx-release-publish', inferred: [true, false] },
    ])('reads a crate again once $change', async ({ files, target, inferred }, { workspace, crates }) => {
        const before = await crates(PACKAGES).graph(rust);

        const after = await workspace.write(files).graph(rust);

        expect([before, after].map(({ nodes }) => target in (nodes['kit']?.data.targets ?? {}))).toStrictEqual(inferred);
    });
});

describe('build', () => {
    test.for([
        { layout: 'the default target folder', files: {}, folder: undefined, configuration: undefined, printed: '1 unwind\n' },
        { layout: 'the folder build.target-dir names', files: { '.cargo/config.toml': '[build]\ntarget-dir = "out"\n' }, folder: undefined, configuration: undefined, printed: '1 unwind\n' },
        { layout: 'the folder CARGO_TARGET_DIR names', files: {}, folder: 'elsewhere', configuration: undefined, printed: '1 unwind\n' },
        { layout: 'the folder of the host-tuple build target', files: { '.cargo/config.toml': '[build]\ntarget = "host-tuple"\n' }, folder: undefined, configuration: undefined, printed: '1 unwind\n' },
        { layout: 'the release folder', files: {}, folder: undefined, configuration: 'release', printed: '1 unwind\n' },
        { layout: 'the folder of the dist profile the workspace defines for releases', files: { 'Cargo.toml': `${WORKSPACE}\n[profile.dist]\ninherits = "release"\npanic = "abort"\n` }, folder: undefined, configuration: 'release', printed: '1 abort\n' },
    ])('states as its one output the binary cargo writes into $layout, which an earlier graph did not know', async ({ files, folder, configuration, printed }, { workspace, crates, cargo }) => {
        await crates(PACKAGES).graph(rust);
        vi.stubEnv('CARGO_TARGET_DIR', folder);
        const graph = await workspace.write(files).graph(rust);
        cargo('generate-lockfile');
        const before = workspace.files('.cache');
        const task = { graph, project: 'app', target: 'build', configuration };

        const { success } = await workspace.execute(cargoExecutor, task);

        const target = relative(workspace.root, decodeMetadata(cargo('metadata', '--no-deps', '--format-version', '1').stdout).target_directory);
        const [binary = '', ...others] = workspace.cached(task);

        expect(success).toBe(true);
        expect(others).toStrictEqual([]);
        expect(execFileSync(join(workspace.root, binary), { encoding: 'utf-8' })).toBe(printed);
        expect(workspace.files('.cache', target).difference(before)).toStrictEqual(new Set());
    });

    const building = (target: string) => `[build]\ntarget = ${target}\n`;

    test.for([
        { case: 'no build target', files: {}, home: '', variable: undefined },
        { case: 'an empty list', files: { '.cargo/config.toml': building('[]') }, home: '', variable: undefined },
        { case: 'lists of the workspace, the Cargo home and the environment', files: { '.cargo/config.toml': building('["wasm32-unknown-unknown"]') }, home: building('["thumbv8m.main-none-eabi"]'), variable: 'aarch64-unknown-linux-gnu x86_64-pc-windows-msvc' },
        { case: 'the environment over a string', files: { '.cargo/config.toml': building('"wasm32-unknown-unknown"') }, home: '', variable: 'aarch64-unknown-linux-gnu' },
        {
            case: 'an included file, which a later one overrides',
            files: { '.cargo/config.toml': 'include = ["first.toml", { path = "later.toml" }, { path = "absent.toml", optional = true }]\n', '.cargo/first.toml': building('"aarch64-unknown-linux-gnu"'), '.cargo/later.toml': building('"wasm32-unknown-unknown"') },
            home: '',
            variable: undefined,
        },
        { case: 'the target a crate forces', files: { 'crates/app/Cargo.toml': 'cargo-features = ["per-package-target"]\n\n[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\nforced-target = "wasm32-unknown-unknown"\n' }, home: '', variable: 'aarch64-unknown-linux-gnu' },
    ])('states outputs in exactly the folders cargo builds into for $case', async ({ files, home, variable }, { crates, cargo }) => {
        writeFileSync(join(process.env['CARGO_HOME'] ?? '', 'config.toml'), home);
        vi.stubEnv('CARGO_BUILD_TARGET', variable);
        const graph = await crates({ app: { files: { 'src/main.rs': 'fn main() {}\n' } } })
            .write(files)
            .graph(rust);

        const { units } = decodeUnits(cargo('build', '--package', 'app', '--unit-graph', '-Zunstable-options').stdout);

        const folders = Workspace.outputs({ graph, project: 'app', target: 'build' }).map((output) => dirname(dirname(output)));

        expect(new Set(folders)).toStrictEqual(new Set(units.map(({ platform }) => join('target', platform ?? ''))));
    });
});

describe('check', () => {
    test.for([
        { case: 'a crate holding only a binary', files: {}, project: 'app' },
        { case: 'a library beside an example that cannot compile', files: { 'crates/kit/examples/rejected.rs': 'compile_error!("a lint example");\n' }, project: 'kit' },
    ])('passes $case', async ({ files, project }, { workspace, crates, cargo }) => {
        const graph = await crates(PACKAGES).write(files).graph(rust);
        cargo('generate-lockfile');

        await expect(workspace.execute(cargoExecutor, { graph, project, target: 'check--clippy' })).resolves.toMatchObject({ success: true });
    });

    test.for([
        { tool: 'rustdoc alone', link: 'missing_item', body: '1', clippy: true, rustdoc: false },
        { tool: 'Clippy alone', link: 'one', body: '1 + 0', clippy: false, rustdoc: true },
        { tool: 'both tools', link: 'missing_item', body: '1 + 0', clippy: false, rustdoc: false },
    ])('prints every finding of $tool where warnings are denied', async ({ link, body, clippy, rustdoc }, { workspace, crates, cargo }) => {
        const graph = await crates({ kit: { files: { 'src/lib.rs': `/// See [${link}].\npub fn one() -> u32 { ${body} }\n` } } })
            .write({ '.cargo/config.toml': '[build]\nwarnings = "deny"\n' })
            .graph(rust);
        cargo('generate-lockfile');

        const checked = await Promise.all(
            ['check--clippy', 'check--rustdoc'].map(async (target) => {
                const batch = await workspace.batch(cargoExecutor, { graph, projects: ['kit'], target });
                return batch[`kit:${target}`];
            }),
        );

        expect(checked.map((result) => result?.success)).toStrictEqual([clippy, rustdoc]);
        expect([checked[0]?.terminalOutput.includes('identity_op'), checked[1]?.terminalOutput.includes('unresolved link')]).toStrictEqual([!clippy, !rustdoc]);
    });

    test('checks and fixes a crate the workspace lints through Dylint with it on every system but Windows', async ({ workspace, crates }) => {
        const dylint = process.platform === 'win32' ? [] : ['dylint'];
        const graph = await crates({ ...PACKAGES, ...LINTS })
            .write({ 'Cargo.toml': LINTED })
            .graph(rust);

        const { commands } = await workspace.targetOptions(cargoExecutor.options, { graph, project: 'kit', target: 'fix' });
        const checks = Record.keys(graph.nodes['kit']?.data.targets ?? {}).filter((target) => target.startsWith('check--'));

        expect([checks.toSorted(), commands.map(({ args }) => args[0])]).toStrictEqual([
            ['check--clippy', ...dylint.map((tool) => `check--${tool}`), 'check--rustdoc'],
            ['clippy', ...dylint],
        ]);
    });
});

describe('test', () => {
    const marking = (name: string) => `std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/${name}"), "").unwrap();`;
    const tested = `/// ~~~\n/// ${marking('documented')}\n/// ~~~\n${ONE}\n#[test]\nfn unit() {\n    ${marking('unit')}\n}\n`;

    test.for([
        { case: 'unit and documentation tests through nextest and rustdoc', files: NEXTEST, manifest: '', expectedRuns: { unit: true, documented: true } },
        { case: 'unit and documentation tests through cargo test without a nextest configuration', files: {}, manifest: '', expectedRuns: { unit: true, documented: true } },
        { case: 'documentation tests alone for a library that turns its unit tests off', files: NEXTEST, manifest: '\n[lib]\ntest = false\n', expectedRuns: { unit: false, documented: true } },
    ])('runs $case', async ({ files, manifest, expectedRuns }, { workspace, crates, cargo }) => {
        const graph = await crates({ kit: { manifest, files: { 'src/lib.rs': tested } } })
            .write(files)
            .graph(rust);
        cargo('generate-lockfile');

        const suites = Record.keys(Record.filter(graph.nodes['kit']?.data.targets ?? {}, ({ executor }, target) => target.startsWith('test') && executor === '@rasm/nx-rust:cargo'));
        const results = await Promise.all(suites.map((target) => workspace.execute(cargoExecutor, { graph, project: 'kit', target })));

        expect(results.every(({ success }) => success)).toBe(true);
        expect(Record.map(expectedRuns, (_, name) => existsSync(join(workspace.root, 'crates/kit', name)))).toStrictEqual(expectedRuns);
    });
});

describe('bench', () => {
    test('runs a bench no measuring harness names through cargo bench', async ({ workspace, crates, cargo }) => {
        const graph = await crates({ kit: { manifest: '\n[[bench]]\nname = "kernel"\nharness = false\n', files: { 'src/lib.rs': ONE, 'benches/kernel.rs': 'fn main() {\n    std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/benched"), "").unwrap();\n}\n' } } }).graph(rust);
        cargo('generate-lockfile');

        const { success } = await workspace.execute(cargoExecutor, { graph, project: 'kit', target: 'bench' });

        expect([success, existsSync(join(workspace.root, 'crates/kit/benched'))]).toStrictEqual([true, true]);
    });
});

describe('install', () => {
    test.beforeEach(({ workspace }) => {
        vi.stubEnv('CARGO_INSTALL_ROOT', join(workspace.root, '.install'));
    });

    test('installs every binary of a crate into bin of the Cargo install root, built in the release profile', async ({ workspace, crates, cargo }) => {
        const graph = await crates({ cli: { files: { 'src/main.rs': 'fn main() {\n    println!("{}", cfg!(debug_assertions));\n}\n', 'src/bin/second.rs': 'fn main() {\n    println!("second");\n}\n' } } })
            .write({ 'Cargo.toml': `${WORKSPACE}\n[profile.dev]\ndebug-assertions = false\n\n[profile.release]\ndebug-assertions = true\n` })
            .graph(rust);
        cargo('generate-lockfile');
        await workspace.execute(cargoExecutor, { graph, project: 'cli', target: 'build', configuration: 'release' });

        const { success } = await workspace.execute(installExecutor, { graph, project: 'cli', target: 'install' });

        expect(success).toBe(true);
        expect(['cli', 'second'].map((binary) => execFileSync(join(workspace.root, '.install/bin', binary), { encoding: 'utf-8' }))).toStrictEqual(['true\n', 'second\n']);
    });

    test('fails where a file stands in place of the bin folder, after the build succeeds', async ({ workspace, crates, cargo }) => {
        const graph = await crates(PACKAGES).write({ '.install/bin': '' }).graph(rust);
        cargo('generate-lockfile');
        const buildResult = await workspace.execute(cargoExecutor, { graph, project: 'app', target: 'build', configuration: 'release' });

        await expect(workspace.execute(installExecutor, { graph, project: 'app', target: 'install' })).rejects.toThrow(/^AlreadyExists: FileSystem\.makeDirectory \(.*\.install\/bin\)/v);
        expect(buildResult).toMatchObject({ success: true });
    });
});

describe('pack', () => {
    test('archives a crate beside the workspace crate it depends on, its manifest, sources, and lock inside', async ({ workspace, crates, cargo }) => {
        const graph = await crates(PACKAGES).graph(rust);
        cargo('generate-lockfile');
        const task = { graph, project: 'app', target: 'pack' };

        const { success } = await workspace.execute(cargoExecutor, task);

        const [archive = ''] = workspace.cached(task);

        expect(success).toBe(true);
        expect(execFileSync('tar', ['-tzf', join(workspace.root, archive)], { encoding: 'utf-8' }).split('\n')).toStrictEqual(expect.arrayContaining(['app-0.1.0/Cargo.lock', 'app-0.1.0/Cargo.toml', 'app-0.1.0/src/main.rs']));
    });

    test('packs exactly the crates cargo package accepts, refusing one whose path dependency publishes nowhere', async ({ crates, cargo }) => {
        const closures = { app: ['app', 'kit'], kit: ['kit'], 'nx-suite-unpublished': ['nx-suite-unpublished'], 'nx-suite-dependent': ['nx-suite-dependent', 'nx-suite-unpublished'] };
        const graph = await crates({
            ...PACKAGES,
            'nx-suite-unpublished': { manifest: 'publish = false\n', files: { 'src/lib.rs': ONE } },
            'nx-suite-dependent': { manifest: '\n[dependencies]\nnx-suite-unpublished = { path = "../nx-suite-unpublished", version = "0.1.0" }\n', files: { 'src/main.rs': 'fn main() {}\n' } },
        }).graph(rust);
        cargo('generate-lockfile');

        const accepted = Record.keys(Record.filter(closures, (packages) => cargo('package', ...packages.flatMap((name) => ['--package', name]), '--no-verify', '--locked').status === 0));

        expect(accepted).toStrictEqual(['app', 'kit', 'nx-suite-unpublished']);
        expect(Record.keys(closures).filter((name) => 'pack' in (graph.nodes[name.replaceAll('-', '_')]?.data.targets ?? {}))).toStrictEqual(accepted);
    });

    test('packs and publishes a crate with a Git dependency exactly where cargo package accepts it', async ({ crates, cargo }) => {
        const git = 'git = "https://example.invalid/dependency"';
        const dependencies = { normal: `[dependencies]\nsource = { ${git} }\n`, inherited: "[target.'cfg(any( unix, windows ))'.build-dependencies]\nsource.workspace = true\n", development: '[dev-dependencies]\nsource.workspace = true\n', versioned: `[dependencies]\nsource = { ${git}, version = "1" }\n` };
        const graph = await crates(Record.map(dependencies, (table) => ({ manifest: `\n${table}`, files: { 'src/lib.rs': '' } })))
            .write({ 'Cargo.toml': `${WORKSPACE}\n[workspace.dependencies]\nsource = { ${git}, package = "upstream" }\n` })
            .graph(rust);

        const accepted = Record.keys(dependencies).filter((name) => cargo('package', '--package', name, '--allow-dirty', '--exclude-lockfile', '--no-verify', '--offline').status === 0);

        expect(accepted).toStrictEqual(['development', 'versioned']);
        expect(['pack', 'nx-release-publish'].map((target) => Record.keys(dependencies).filter((name) => target in (graph.nodes[name]?.data.targets ?? {})))).toStrictEqual([accepted, accepted]);
    });
});

describe('nx-release-publish', () => {
    test.for([
        { registry: 'crates.io', manifest: '', credential: 'CARGO_REGISTRY_TOKEN', index: 'https://index.crates.io/3/a/app', command: 'publish --package app --locked' },
        { registry: 'crates.io, which the publish list names crates-io', manifest: 'publish = ["crates-io"]\n', credential: 'CARGO_REGISTRY_TOKEN', index: 'https://index.crates.io/3/a/app', command: 'publish --package app --locked' },
        { registry: 'the one private registry of the publish list', manifest: 'publish = ["private"]\n', credential: 'CARGO_REGISTRIES_PRIVATE_TOKEN', index: 'https://registry.example.com/api/index/3/a/app', command: 'publish --package app --registry private --locked' },
    ])('publishes a crate its index lacks to $registry with $credential', async ({ manifest, credential, index, command }, { workspace, crates }) => {
        workspace.install(import.meta.resolve('nx/package.json'));
        crates({ ...PACKAGES, app: { ...PACKAGES.app, manifest: manifest + PACKAGES.app.manifest } })
            .write({ '.cargo/config.toml': '[registries.private]\nindex = "sparse+https://registry.example.com/api/index"\n', '.gitignore': '.bin\n*.txt\nnode_modules\n', 'nx.json': '{ "release": { "projects": ["*"], "projectsRelationship": "independent" } }' })
            .committed('app@0.1.0');
        const graph = await workspace.graph(rust);
        workspace.commands(RECORDING);
        vi.stubEnv(credential, 'token');
        const requested = vi.spyOn(globalThis, 'fetch').mockResolvedValue(new Response(null, { status: 404 }));

        await workspace.execute(releasePublishExecutor, { graph, project: 'app', target: 'nx-release-publish' });

        expect(requested.mock.calls.map(([input, init]) => new Request(input, init).url)).toStrictEqual([index]);
        expect(recorded(workspace.root)).toStrictEqual([command]);
    });
});

describe('upgrade', () => {
    test.for([
        { case: 'the Dylint libraries and the toolchain they pin first', files: { 'Cargo.toml': LINTED }, commands: ['dylint', 'upgrade', 'update'] },
        { case: 'no Dylint library where the workspace names none', files: {}, commands: ['upgrade', 'update'] },
    ])('moves $case', async ({ files, commands }, { workspace, crates }) => {
        const graph = await crates({ ...PACKAGES, ...LINTS })
            .write({ 'package.json': '{ "name": "repo", "private": true, "nx": {} }', ...files })
            .graph(rust);
        workspace.commands(RECORDING, { path: '' });

        const { success } = await workspace.execute(upgradeExecutor, { graph, project: 'repo', target: 'upgrade' });

        expect(success).toBe(true);
        expect(recorded(workspace.root).map((line) => line.split(' ')[0])).toStrictEqual(commands);
    });
});
