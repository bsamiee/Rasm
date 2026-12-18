import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, globSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { stdout } from 'node:process';
import rust from '@rasm/nx-rust';
import { runCargo } from '@rasm/nx-rust/executors/cargo/executor';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/rust-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNIFIED = '[unstable]\nfeature-unification = true\n\n[resolver]\nfeature-unification = "workspace"\n';
const crates = {
    'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    '.config/nextest.toml': '[profile.default]\nfail-fast = false\n',
    '.cargo/config.toml': UNIFIED,
    'crates/two/Cargo.toml': '[package]\nname = "two"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/two/src/lib.rs': 'pub fn two() -> u32 {\n    2\n}\n\n#[test]\nfn two_is_two() {\n    assert_eq!(two(), 2);\n}\n',
    'crates/app/Cargo.toml': '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ntwo = { path = "../two", version = "0.1.0" }\n',
    'crates/app/src/main.rs': 'fn main() {\n    println!("{}", two::two());\n}\n\n#[test]\nfn reads_two() {\n    assert_eq!(two::two(), 2);\n}\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const ran = (name: string) => `#[test]\nfn ${name}() {\n    let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis();\n    std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/ran"), at.to_string()).unwrap();\n}\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('cargo batch', () => {
    test('fails the crate that does not compile with its own diagnostic, and skips the dependent whose own build succeeds beside it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...crates,
                'crates/app/Cargo.toml': '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\n\n[dev-dependencies]\ntwo = { path = "../two", version = "0.1.0" }\n',
                'crates/app/src/main.rs': 'fn main() {}\n\n#[test]\nfn reads_two() {\n    assert_eq!(two::two(), 2);\n}\n',
                'crates/two/src/lib.rs': 'pub fn two() -> u32 {\n    absent_function()\n}\n',
            })
            .graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const results = await workspace.batch(runCargo, { graph, projects: ['app', 'two'], target: 'build' });

        expect(Record.map(results, ({ success, status }) => ({ success, status }))).toStrictEqual({ 'two:build': { success: false, status: undefined }, 'app:build': { success: false, status: 'skipped' } });
        expect([results['two:build']?.terminalOutput.includes('absent_function'), existsSync(join(workspace.root, 'target/debug/app'))]).toStrictEqual([true, true]);
    });

    test.for([
        { case: 'selected crate', projects: ['app', 'two'] as const },
        { case: 'dependency no task selects', projects: ['app'] as const },
    ])('prints diagnostic of $case once, in output of its task or else as command ends', async ({ projects }, { workspace }) => {
        const graph = await workspace.write({ ...crates, 'crates/two/src/lib.rs': 'pub fn two() -> u32 {\n    absent_function()\n}\n' }).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const written = vi.spyOn(stdout, 'write').mockReturnValue(true);
        const logged = vi.spyOn(console, 'log').mockReturnValue(undefined);

        const results = await workspace.batch(runCargo, { graph, projects, target: 'build' });

        const printed = [...written.mock.calls.map(([chunk]) => String(chunk)), ...logged.mock.calls.map(([text]) => String(text)), ...Record.values(results).map(({ terminalOutput }) => terminalOutput)].join('');

        expect(printed.split('cannot find function').length - 1).toBe(1);
        expect(logged.mock.calls.filter(([line]) => String(line).includes('cannot find function')).map((args) => args.length)).toStrictEqual(projects.length === 1 ? [1] : []);
    });

    test('compiles a crate reading the hash of its module files once over a batch of its dependent and a batch of both', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...crates,
                'Cargo.toml': `${crates['Cargo.toml']}\n[workspace.metadata.dylint]\nlibraries = [{ path = "crates/lints" }]\n`,
                'crates/lints/Cargo.toml': '[package]\nname = "lints"\nversion = "0.0.0"\nedition = "2024"\n',
                'crates/lints/src/lib.rs': '',
                'crates/two/src/lib.rs': 'pub const MODULES: Option<&str> = option_env!("LINTS_MODULE_FILES_two");\n\npub fn two() -> u32 {\n    2\n}\n',
            })
            .graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const compiled = () => globSync('target/debug/**/libtwo-*.rlib', { cwd: workspace.root }).map((file) => statSync(join(workspace.root, file)).mtimeMs);
        await workspace.batch(runCargo, { graph, projects: ['app'], target: 'build' });
        const isolated = compiled();

        await workspace.batch(runCargo, { graph, projects: ['app', 'two'], target: 'build' });

        expect([isolated.length, compiled()]).toStrictEqual([1, isolated]);
    });

    test('stamps each crate from the start of its command to the last message of its own package, the dependency ending before its dependent', async ({ workspace }) => {
        const graph = await workspace.write(crates).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const before = vi.getRealSystemTime();

        const results = await workspace.batch(runCargo, { graph, projects: ['app', 'two'], target: 'build' });

        const after = vi.getRealSystemTime();

        expect(Record.map(results, ({ startTime = 0, endTime = 0 }) => [before, startTime, endTime, after].filter((at, index, times) => at < (times[index - 1] ?? at)))).toStrictEqual({ 'two:build': [], 'app:build': [] });
        expect((results['app:build']?.endTime ?? 0) - (results['two:build']?.endTime ?? 0)).toBeGreaterThan(0);
    });

    test.for([
        { case: 'selected unification cargo defaults to', written: {}, isolated: { 'a:build': true, 'b:build': false } },
        { case: 'workspace unification', written: { '.cargo/config.toml': UNIFIED }, isolated: { 'a:build': false, 'b:build': false } },
    ])('decides each crate as cargo builds it individually, where another selected crate turns on feature of shared dependency, under $case', async ({ written, isolated }, { workspace, shared }) => {
        const graph = await workspace.write({ ...shared, ...written }).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const built = Record.fromIterableWith(['a', 'b'], (crate) => [`${crate}:build`, spawnSync(...workspace.spawned('cargo', ['build', '--package', crate, '--quiet'])).status === 0] as const);

        const results = await workspace.batch(runCargo, { graph, projects: ['a', 'b'], target: 'build' });

        expect([built, Record.map(results, ({ success }) => success)]).toStrictEqual([isolated, isolated]);
    });
});

describe('test batch', () => {
    test.for([
        { case: 'unit tests run through Cargo', config: {}, excerpt: '#[test]\nfn two_is_three() {\n    assert_eq!(two(), 3);\n}' },
        { case: 'doctests run after nextest', config: { '.config/nextest.toml': crates['.config/nextest.toml'] }, excerpt: '/// ```\n/// assert_eq!(two::two(), 3);\n/// ```' },
    ])('keeps a passing crate successful when its peer fails $case', async ({ config, excerpt }, { workspace }) => {
        const graph = await workspace.write({ ...Record.remove(crates, '.config/nextest.toml'), ...config, 'crates/app/src/lib.rs': '/// ```\n/// assert_eq!(app::app(), 2);\n/// ```\npub fn app() -> u32 {\n    two::two()\n}\n', 'crates/two/src/lib.rs': `${excerpt}\n${crates['crates/two/src/lib.rs']}` }).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const results = await workspace.batch(runCargo, { graph, projects: ['app', 'two'], target: 'test' });

        expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'two:test': false, 'app:test': true });
    });

    test.for([
        { case: 'its own failing test', source: 'pub fn two() -> u32 {\n    2\n}\n\n#[test]\nfn two_is_three() {\n    assert_eq!(two(), 3);\n}\n', said: 'two_is_three' },
        { case: 'no test at all, though it builds', source: 'pub fn two() -> u32 {\n    2\n}\n', said: 'two: no tests to run\n' },
    ])('fails the crate holding $case and passes the crate whose tests pass', async ({ source, said }, { workspace }) => {
        const graph = await workspace.write({ ...crates, 'crates/two/src/lib.rs': source }).graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const results = await workspace.batch(runCargo, { graph, projects: ['app', 'two'], target: 'test' });

        expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'two:test': false, 'app:test': true });
        expect([results['two:test']?.terminalOutput.includes(said), results['app:test']?.terminalOutput.includes(said)]).toStrictEqual([true, false]);
    });

    test('stamps each crate from the start of its command to the suite event of its own package, which follows the run of its own test', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...crates,
                'crates/two/Cargo.toml': '[package]\nname = "two"\nversion = "0.1.0"\nedition = "2024"\n\n[lib]\ndoctest = false\n',
                'crates/two/src/lib.rs': `pub fn two() -> u32 {\n    2\n}\n\n${ran('two_ran')}`,
                'crates/app/src/main.rs': `fn main() {\n    println!("{}", two::two());\n}\n\n${ran('app_ran')}`,
            })
            .graph(rust);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const before = vi.getRealSystemTime();

        const results = await workspace.batch(runCargo, { graph, projects: ['app', 'two'], target: 'test' });

        const after = vi.getRealSystemTime();

        expect(Record.map(results, ({ startTime = 0, endTime = 0 }) => [before, startTime, endTime, after].filter((at, index, times) => at < (times[index - 1] ?? at)))).toStrictEqual({ 'two:test': [], 'app:test': [] });
        expect(['two', 'app'].filter((crate) => (results[`${crate}:test`]?.endTime ?? 0) < Number(readFileSync(join(workspace.root, 'crates', crate, 'ran'), 'utf-8')))).toStrictEqual([]);
    });
});
