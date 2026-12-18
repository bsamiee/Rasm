import { execFileSync } from 'node:child_process';
import { existsSync, globSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { platform } from 'node:process';
import { Suite } from '@rasm/benchmark/suite';
import rust from '@rasm/nx-rust';
import { bench } from '@rasm/nx-rust/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Formatter, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cargo-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COPYING = 'fn main() {\n    let args: Vec<String> = std::env::args().collect();\n    let output = args.iter().position(|arg| arg == "--output").unwrap() + 1;\n    std::fs::copy(concat!("reports/", env!("CARGO_CRATE_NAME"), ".json"), &args[output]).unwrap();\n}\n';
const MEASURED = { name: 'kernel', digest: 'checked', threads: 'one' };
const ALLOCATED = { ...MEASURED, alloc_count: [3], alloc_bytes: [32], peak_bytes: [32], live_bytes: [0] };
const COUNTED = { ...MEASURED, instructions: [100], cycles: [100], p_cycles: [98] };
const SOURCES = {
    '.gitignore': '/target/\n/.artifacts/\n/.bin/\n/.cache/\n/.cargo-home/\n/node_modules/\n',
    'Cargo.toml': '[workspace]\nmembers = ["benchmarks/*"]\nresolver = "3"\n',
    'benchmarks/kernels/Cargo.toml': `[package]\nname = "kernels"\nedition = "2024"\npublish = false\nautobenches = false\n${['timing', 'alloc', 'counters', 'paired'].map((name) => `\n[[bench]]\nname = "${name}"\nharness = false\n`).join('')}`,
    'benchmarks/kernels/src/lib.rs': '',
    'benchmarks/kernels/benches/alloc.rs': COPYING,
    'benchmarks/kernels/benches/counters.rs': COPYING,
    'benchmarks/kernels/benches/timing.rs':
        'fn main() {\n    if std::env::args().any(|arg| arg == "--test") { return; }\n    let folder = std::path::PathBuf::from(std::env::var("CRITERION_HOME").unwrap()).join("kernel/easy/new");\n    std::fs::create_dir_all(&folder).unwrap();\n    for report in ["benchmark.json", "sample.json"] { std::fs::copy(std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../reports").join(report), folder.join(report)).unwrap(); }\n}\n',
    'benchmarks/kernels/benches/cases.txt': 'kernel\n',
    'benchmarks/kernels/benches/paired.rs':
        'fn main() {\n    let args: Vec<String> = std::env::args().collect();\n    if args[1] == "list" { print!("{}", include_str!("cases.txt")); return; }\n    let folder = args.iter().position(|arg| arg == "--dump").unwrap() + 1;\n    std::fs::copy("reports/paired.csv", std::path::Path::new(&args[folder]).join("kernel.csv")).unwrap();\n}\n',
    'reports/alloc.json': Formatter.formatJson([ALLOCATED]),
    'reports/counters.json': Formatter.formatJson([COUNTED]),
    'reports/benchmark.json': '{"group_id":"kernel","function_id":"easy","value_str":null,"throughput":null,"full_id":"kernel/easy","directory_name":"kernel/easy","title":"kernel/easy"}',
    'reports/sample.json': '{"sampling_mode":"Linear","iters":[2.0,4.0,8.0],"times":[20.0,44.0,96.0]}',
    'reports/paired.csv': '1000,1000,100\n'.repeat(500),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const it = test.extend('measured', async ({ workspace, cargo }) => {
    const sysroot = execFileSync(...workspace.spawned('rustc', ['--print', 'sysroot'], { encoding: 'utf-8' })).trim();
    vi.stubEnv('RUSTC', join(sysroot, 'bin', platform === 'win32' ? 'rustc.exe' : 'rustc'));
    vi.stubEnv('CARGO_HOME', join(workspace.root, '.cargo-home'));
    const graph = await workspace.write(SOURCES).graph(rust);
    cargo('generate-lockfile');
    workspace.committed();
    return (configuration: string, overrides: object = {}) => workspace.execute(bench, { graph, project: 'kernels', target: 'bench', configuration }, { baseRef: 'main', ...overrides });
});

describe('bench executor', () => {
    it('divides each Criterion measurement by its iterations, and keeps no report of a smoke run', async ({ workspace, measured }) => {
        await measured('smoke');
        const smoked = globSync('**/suite.json', { cwd: join(workspace.root, 'target/bench') });

        await measured('timing');

        const [report = ''] = globSync('**/suite.json', { cwd: join(workspace.root, 'target/bench') });

        expect(smoked).toStrictEqual([]);
        expect(Schema.decodeSync(Suite.Json)(readFileSync(join(workspace.root, 'target/bench', report), 'utf-8')).benchmarks).toStrictEqual([{ name: 'kernel/easy', metrics: { wall_ns: { samples: [10, 11, 12], unit: 'ns', polarity: 'lower', budget: 'latency' } } }]);
    });

    it.for([
        { harness: 'alloc', case: 'one byte kept past the call against a baseline of none', changed: { 'reports/alloc.json': Formatter.formatJson([{ ...ALLOCATED, live_bytes: [1] }]) }, refusal: /live_bytes/v },
        { harness: 'counters', case: 'two percent more instructions', changed: { 'reports/counters.json': Formatter.formatJson([{ ...COUNTED, instructions: [102] }]) }, refusal: /instructions/v },
        { harness: 'counters', case: 'a one-thread run with 97 of 100 cycles on performance cores', changed: { 'reports/counters.json': Formatter.formatJson([{ ...COUNTED, p_cycles: [97] }]) }, refusal: /P-core residency/v },
    ])('refuses $case from the $harness harness, after passing the recorded counts', async ({ harness, changed, refusal }, { workspace, measured }) => {
        await measured(`update-${harness}`);

        await expect(measured(harness)).resolves.toMatchObject({ success: true });

        workspace.write(changed);

        await expect(measured(harness)).rejects.toSatisfy(matchError(refusal));
    });

    it('counts a pooled run on any mix of cores', async ({ workspace, measured }) => {
        workspace.write({ 'reports/counters.json': Formatter.formatJson([{ ...COUNTED, threads: 'pool', p_cycles: [50] }]) });

        await expect(measured('update-counters')).resolves.toMatchObject({ success: true });
        expect(existsSync(join(workspace.root, 'benchmarks/baselines'))).toBe(true);
    });

    it('compares the head binary with the merge-base binary over every sample', async ({ measured }) => {
        await expect(measured('paired')).resolves.toMatchObject({ success: true });
    });

    it.for([
        { case: 'a head half again as slow', changed: { 'reports/paired.csv': '1000,1500,100\n'.repeat(500) }, overrides: {}, refusal: /regression/v },
        { case: 'fewer samples than it asked for', changed: { 'reports/paired.csv': '1000,1000,100\n'.repeat(499) }, overrides: {}, refusal: /499/v },
        { case: 'a case the merge base measures and the head dropped', changed: { 'benchmarks/kernels/benches/cases.txt': 'another\n' }, overrides: {}, refusal: /coverage dropped/v },
        { case: 'a filter that would measure part of the cases', changed: {}, overrides: { __unparsed__: ['kernel'] }, refusal: /unfiltered/v },
    ])('refuses a paired run with $case', async ({ changed, overrides, refusal }, { workspace, measured }) => {
        workspace.write(changed);

        await expect(measured('paired', overrides)).rejects.toSatisfy(matchError(refusal));
    });
});
