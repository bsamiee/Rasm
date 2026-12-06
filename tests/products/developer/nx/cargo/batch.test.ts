import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, globSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { stdout } from 'node:process';
import { execute } from '@rasm/nx-cargo/executors/cargo';
import { it, taskTimes } from '@rasm/testing/nx';
import { Record } from 'effect';
import { describe, expect, vi } from 'vitest';
import { cargo, shared, toolchain } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNIFIED = '[unstable]\nfeature-unification = true\n\n[resolver]\nfeature-unification = "workspace"\n';
const crates = {
    ...toolchain,
    'Cargo.toml': '[workspace]\nresolver = "3"\nmembers = ["crates/*"]\n',
    '.config/nextest.toml': '[profile.default]\nfail-fast = false\n',
    '.cargo/config.toml': UNIFIED,
    'crates/two/Cargo.toml': '[package]\nname = "two"\nversion = "0.1.0"\nedition = "2024"\n',
    'crates/two/src/lib.rs': 'pub fn two() -> u32 {\n    2\n}\n\n#[test]\nfn two_is_two() {\n    assert_eq!(two(), 2);\n}\n',
    'crates/app/Cargo.toml': '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\n\n[dependencies]\ntwo = { path = "../two", version = "0.1.0" }\n',
    'crates/app/src/main.rs': 'fn main() {\n    println!("{}", two::two());\n}\n\n#[test]\nfn reads_two() {\n    assert_eq!(two::two(), 2);\n}\n',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const ran = (test: string) => `#[test]\nfn ${test}() {\n    let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis();\n    std::fs::write(concat!(env!("CARGO_MANIFEST_DIR"), "/ran"), at.to_string()).unwrap();\n}\n`;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('cargo batch', () => {
    it('fails the crate that does not compile with its own diagnostic, and skips the dependent whose own build succeeds beside it', async ({ workspace }) => {
        const graph = await workspace
            .write({
                ...crates,
                'crates/app/Cargo.toml': '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\n\n[dev-dependencies]\ntwo = { path = "../two", version = "0.1.0" }\n',
                'crates/app/src/main.rs': 'fn main() {}\n\n#[test]\nfn reads_two() {\n    assert_eq!(two::two(), 2);\n}\n',
                'crates/two/src/lib.rs': 'pub fn two() -> u32 {\n    absent_function()\n}\n',
            })
            .graph(cargo);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const results = await workspace.batch(execute, graph, ['app', 'two'], 'build--cargo');

        expect(Record.map(results, ({ success, status }) => ({ success, status }))).toStrictEqual({ 'two:build--cargo': { success: false, status: undefined }, 'app:build--cargo': { success: false, status: 'skipped' } });
        expect([results['two:build--cargo']?.terminalOutput.includes('absent_function'), existsSync(join(workspace.root, 'target/debug/app'))]).toStrictEqual([true, true]);
    });

    it.for([
        { case: 'a selected crate', projects: ['app', 'two'] as const },
        { case: 'a dependency no task selects', projects: ['app'] as const },
    ])('prints the diagnostic of $case once, in the output of its task or else as the command ends', async ({ projects }, { workspace }) => {
        const graph = await workspace.write({ ...crates, 'crates/two/src/lib.rs': 'pub fn two() -> u32 {\n    absent_function()\n}\n' }).graph(cargo);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const [written, logged] = [vi.spyOn(stdout, 'write').mockReturnValue(true), vi.spyOn(console, 'log').mockReturnValue(undefined)];

        const results = await workspace.batch(execute, graph, projects, 'build--cargo');

        const printed = [...written.mock.calls.map(([chunk]) => String(chunk)), ...logged.mock.calls.map(([text]) => String(text)), ...Record.values(results).map(({ terminalOutput }) => terminalOutput)].join('');

        expect(printed.split('cannot find function').length - 1).toBe(1);
    });

    it('compiles a crate reading the hash of its module files once over a batch of its dependent and a batch of both', async ({ workspace }) => {
        const graph = await workspace.write({ ...crates, 'crates/two/src/lib.rs': 'pub const MODULES: Option<&str> = option_env!("RASM_MODULE_FILES_two");\n\npub fn two() -> u32 {\n    2\n}\n' }).graph(cargo);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const compiled = () => globSync('target/debug/**/libtwo-*.rlib', { cwd: workspace.root }).map((file) => statSync(join(workspace.root, file)).mtimeMs);
        await workspace.batch(execute, graph, ['app'], 'build--cargo');
        const alone = compiled();

        await workspace.batch(execute, graph, ['app', 'two'], 'build--cargo');

        expect([alone.length, compiled()]).toStrictEqual([1, alone]);
    });

    it('stamps each crate from the start of its command to the last message of its own package, the dependency ending before its dependent', async ({ workspace }) => {
        const graph = await workspace.write(crates).graph(cargo);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const before = vi.getRealSystemTime();

        const results = await workspace.batch(execute, graph, ['app', 'two'], 'build--cargo');

        const after = vi.getRealSystemTime();

        expect(results).toStrictEqual({ 'two:build--cargo': taskTimes(before, after), 'app:build--cargo': taskTimes(before, after) });
        expect((results['app:build--cargo']?.endTime ?? 0) - (results['two:build--cargo']?.endTime ?? 0)).toBeGreaterThan(0);
    });

    it.for([
        { case: 'the selected unification cargo defaults to', written: {}, alone: { 'a:build--cargo': true, 'b:build--cargo': false } },
        { case: 'workspace unification', written: { '.cargo/config.toml': UNIFIED }, alone: { 'a:build--cargo': false, 'b:build--cargo': false } },
    ])('decides each crate as cargo builds it alone, where another selected crate turns on a feature of their shared dependency, under $case', async ({ written, alone }, { workspace }) => {
        const graph = await workspace.write({ ...shared, ...written }).graph(cargo);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const built = Record.fromIterableWith(['a', 'b'], (crate) => [`${crate}:build--cargo`, spawnSync(...workspace.spawned('cargo', ['build', '--package', crate, '--quiet'])).status === 0] as const);

        const results = await workspace.batch(execute, graph, ['a', 'b'], 'build--cargo');

        expect([built, Record.map(results, ({ success }) => success)]).toStrictEqual([alone, alone]);
    });
});

describe('nextest batch', () => {
    it.for([
        { case: 'its own failing test', source: 'pub fn two() -> u32 {\n    2\n}\n\n#[test]\nfn two_is_three() {\n    assert_eq!(two(), 3);\n}\n', said: 'two_is_three' },
        { case: 'no test at all, though it builds', source: 'pub fn two() -> u32 {\n    2\n}\n', said: 'two: no tests to run\n' },
    ])('fails the crate holding $case and passes the crate whose tests pass', async ({ source, said }, { workspace }) => {
        const graph = await workspace.write({ ...crates, 'crates/two/src/lib.rs': source }).graph(cargo);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));

        const results = await workspace.batch(execute, graph, ['app', 'two'], 'test--nextest');

        expect(Record.map(results, ({ success }) => success)).toStrictEqual({ 'two:test--nextest': false, 'app:test--nextest': true });
        expect([results['two:test--nextest']?.terminalOutput.includes(said), results['app:test--nextest']?.terminalOutput.includes(said)]).toStrictEqual([true, false]);
    });

    it('stamps each crate from the start of its command to the suite event of its own package, which follows the run of its own test', async ({ workspace }) => {
        const graph = await workspace.write({ ...crates, 'crates/two/src/lib.rs': `pub fn two() -> u32 {\n    2\n}\n\n${ran('two_ran')}`, 'crates/app/src/main.rs': `fn main() {\n    println!("{}", two::two());\n}\n\n${ran('app_ran')}` }).graph(cargo);
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        const before = vi.getRealSystemTime();

        const results = await workspace.batch(execute, graph, ['app', 'two'], 'test--nextest');

        const after = vi.getRealSystemTime();

        expect(results).toStrictEqual({ 'two:test--nextest': taskTimes(before, after), 'app:test--nextest': taskTimes(before, after) });
        expect(['two', 'app'].filter((crate) => (results[`${crate}:test--nextest`]?.endTime ?? 0) < Number(readFileSync(join(workspace.root, 'crates', crate, 'ran'), 'utf-8')))).toStrictEqual([]);
    });
});
