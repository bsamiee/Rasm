import { existsSync, globSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { stdout } from 'node:process';
import rust from '@rasm/nx-rust';
import { cargoExecutor } from '@rasm/nx-rust/executors/cargo/executor';
import { Array, Order, Record, Struct } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cargo-workspace';

// --- [FIXTURES] ------------------------------------------------------------------------

const COPIED = '\n[lib]\ncrate-type = ["lib", "staticlib"]\n';
const FAILING = '#[test]\nfn two_is_three() {\n    assert_eq!(two(), 3);\n}\n';
const NEXTEST = { '.config/nextest.toml': '[profile.default]\nfail-fast = false\n' };
const TWO = 'pub fn two() -> u32 {\n    2\n}\n';
const UNIFIED = { '.cargo/config.toml': '[unstable]\nfeature-unification = true\n\n[resolver]\nfeature-unification = "workspace"\n' };

const BROKEN = { manifest: COPIED, files: { 'src/lib.rs': 'pub fn two() -> u32 {\n    absent_function()\n}\n' } };

const PACKAGES = {
    two: { manifest: COPIED, files: { 'src/lib.rs': `${TWO}\n#[test]\nfn two_is_two() {\n    assert_eq!(two(), 2);\n}\n` } },
    app: { manifest: '\n[dependencies]\ntwo = { path = "../two", version = "0.1.0" }\n', files: { 'src/main.rs': 'fn main() {\n    println!("{}", two::two());\n}\n\n#[test]\nfn reads_two() {\n    assert_eq!(two::two(), 2);\n}\n' } },
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('build batch', () => {
    test('fails the crate that does not compile with its own diagnostic, and skips the dependent whose own build succeeds beside it', async ({ workspace, crates, cargo }) => {
        const graph = await crates({ two: BROKEN, app: { manifest: '\n[dev-dependencies]\ntwo = { path = "../two", version = "0.1.0" }\n', files: { 'src/main.rs': 'fn main() {}\n' } } })
            .write(UNIFIED)
            .graph(rust);
        cargo('generate-lockfile');

        const results = await workspace.batch(cargoExecutor, { graph, projects: ['app', 'two'], target: 'build' });

        expect(Record.map(results, ({ success, status }) => ({ success, status }))).toStrictEqual({ 'two:build': { success: false, status: undefined }, 'app:build': { success: false, status: 'skipped' } });
        expect([results['two:build']?.terminalOutput.includes('absent_function'), existsSync(join(workspace.root, 'target/debug/app'))]).toStrictEqual([true, true]);
    });

    test.for([
        { owner: 'a selected crate in the output of its task', projects: ['app', 'two'] as const, attributed: 1 },
        { owner: 'a dependency no task selects on the console', projects: ['app'] as const, attributed: 0 },
    ])('prints the one diagnostic of $owner', async ({ projects, attributed }, { workspace, crates, cargo }) => {
        const graph = await crates({ ...PACKAGES, two: BROKEN })
            .write(UNIFIED)
            .graph(rust);
        cargo('generate-lockfile');
        const stdoutWrite = vi.spyOn(stdout, 'write').mockReturnValue(true);
        const logged = vi.spyOn(console, 'log').mockReturnValue(undefined);

        const results = await workspace.batch(cargoExecutor, { graph, projects, target: 'build' });

        const diagnostics = (printed: readonly string[]) => printed.join('').split('cannot find function').length - 1;

        expect([diagnostics(Record.values(results).map(Struct.get('terminalOutput'))), diagnostics([...stdoutWrite.mock.calls, ...logged.mock.calls].map(([line]) => String(line)))]).toStrictEqual([attributed, 1 - attributed]);
    });

    test('compiles a crate once over a batch of its dependent and a batch of both, in a workspace it lints through Dylint', async ({ workspace, crates, cargo }) => {
        const graph = await crates({ ...PACKAGES, two: { manifest: COPIED, files: { 'src/lib.rs': `pub const MODULES: Option<&str> = option_env!("LINTS_MODULE_FILES_two");\n\n${TWO}` } }, lints: { files: { 'src/lib.rs': '' } } })
            .write({ ...UNIFIED, 'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n\n[workspace.metadata.dylint]\nlibraries = [{ path = "crates/lints" }]\n' })
            .graph(rust);
        cargo('generate-lockfile');
        const compiled = () => globSync('target/debug/**/libtwo-*.rlib', { cwd: workspace.root }).map((file) => statSync(join(workspace.root, file)).mtimeMs);
        await workspace.batch(cargoExecutor, { graph, projects: ['app'], target: 'build' });
        const alone = compiled();

        await workspace.batch(cargoExecutor, { graph, projects: ['app', 'two'], target: 'build' });

        expect(alone).toHaveLength(1);
        expect(compiled()).toStrictEqual(alone);
    });

    test.for([
        { case: 'selected unification, the default of cargo', files: {}, expected: { plain: true, featured: false } },
        { case: 'workspace unification', files: UNIFIED, expected: { plain: false, featured: false } },
    ])('decides each crate of a batch as cargo builds it alone under $case, where another crate turns on a feature of their shared dependency', async ({ files, expected }, { workspace, crates, cargo }) => {
        const reading = (features: string) => ({ manifest: `${COPIED}\n[dependencies]\ncommon = { path = "../common", version = "0.1.0"${features} }\n`, files: { 'src/lib.rs': '' } });
        const graph = await crates({ common: { manifest: '\n[features]\nextra = []\n', files: { 'src/lib.rs': '#[cfg(feature = "extra")]\ncompile_error!("extra is on");\n' } }, plain: reading(''), featured: reading(', features = ["extra"]') })
            .write(files)
            .graph(rust);
        cargo('generate-lockfile');
        const alone = Record.map(expected, (_, name) => cargo('build', '--package', name, '--quiet').status === 0);

        const results = await workspace.batch(cargoExecutor, { graph, projects: ['plain', 'featured'], target: 'build' });

        expect(alone).toStrictEqual(expected);
        expect(Record.map(expected, (_, name) => results[`${name}:build`]?.success)).toStrictEqual(expected);
    });
});

describe('test batch', () => {
    const app = { manifest: PACKAGES.app.manifest, files: { 'src/lib.rs': '#[test]\nfn reads_two() {\n    assert_eq!(two::two(), 2);\n}\n' } };

    test.for([
        { case: 'its own failing unit test through cargo test', files: {}, target: 'test', source: `${TWO}\n${FAILING}`, said: /^cargo test --locked .* exited 101$/mv },
        { case: 'its own failing unit test through nextest', files: NEXTEST, target: 'test--nextest', source: `${TWO}\n${FAILING}`, said: /^two::[^\n]*two_is_three$/mv },
        { case: 'its own failing documentation test beside passing unit tests', files: NEXTEST, target: 'test--libtest', source: `/// ~~~\n/// assert_eq!(two::two(), 3);\n/// ~~~\n${PACKAGES.two.files['src/lib.rs']}`, said: /^cargo test --doc .* exited 101$/mv },
        { case: 'no test at all, though it builds', files: NEXTEST, target: 'test--nextest', source: TWO, said: /^two: no tests to run$/mv },
    ])('fails the crate holding $case and passes the crate whose tests pass', async ({ files, target, source, said }, { workspace, crates, cargo }) => {
        const graph = await crates({ app, two: { files: { 'src/lib.rs': source } } })
            .write({ ...UNIFIED, ...files })
            .graph(rust);
        cargo('generate-lockfile');

        const results = await workspace.batch(cargoExecutor, { graph, projects: ['app', 'two'], target });

        expect(Record.map(results, ({ success }) => success)).toStrictEqual({ [`two:${target}`]: false, [`app:${target}`]: true });
        expect(results[`two:${target}`]?.terminalOutput).toMatch(said);
    });
});

describe('task times', () => {
    const marking = '#[test]\nfn marks() {\n    let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis();\n    std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/marked"), at.to_string()).unwrap();\n}\n';

    test.for([
        { target: 'build', runsTests: false },
        { target: 'test', runsTests: true },
    ])('spans each crate of a $target batch from the start of its command to the last event of its own package', async ({ target, runsTests }, { workspace, crates, cargo }) => {
        const graph = await crates({ two: { manifest: `${COPIED}doctest = false\n`, files: { 'src/lib.rs': `${TWO}\n${marking}` } }, app: { ...PACKAGES.app, files: { 'src/main.rs': `fn main() {\n    println!("{}", two::two());\n}\n\n${marking}` } } })
            .write({ ...UNIFIED, ...NEXTEST })
            .graph(rust);
        cargo('generate-lockfile');
        const before = vi.getRealSystemTime();

        const results = await workspace.batch(cargoExecutor, { graph, projects: ['app', 'two'], target });

        const after = vi.getRealSystemTime();
        const spans = ['two', 'app'].map((name) => {
            const markerFile = join(workspace.root, 'crates', name, 'marked');
            const { startTime, endTime } = results[`${name}:${target}`] ?? {};
            const hasRun = existsSync(markerFile);
            return { hasRun, times: [before, startTime, ...(hasRun ? [Number(readFileSync(markerFile, 'utf-8'))] : []), endTime, after] };
        });

        expect(spans.map(Struct.get('hasRun'))).toStrictEqual([runsTests, runsTests]);
        expect(spans.map(Struct.get('times'))).toStrictEqual(spans.map(({ times }) => Array.sort(times.map(Number), Order.Number)));
    });

    test('ends a dependency before the dependent that waits for it', async ({ workspace, crates, cargo }) => {
        const graph = await crates(PACKAGES).write(UNIFIED).graph(rust);
        cargo('generate-lockfile');

        const results = await workspace.batch(cargoExecutor, { graph, projects: ['app', 'two'], target: 'build' });

        expect(results['two:build']?.endTime).toBeLessThan(results['app:build']?.endTime ?? 0);
    });
});
