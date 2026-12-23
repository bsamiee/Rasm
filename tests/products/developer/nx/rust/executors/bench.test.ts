import { execFileSync } from 'node:child_process';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { platform } from 'node:process';
import { Suite } from '@rasm/benchmark/suite';
import rust from '@rasm/nx-rust';
import { bench } from '@rasm/nx-rust/executors/bench/executor';
import { matchError } from '@rasm/testing-nx/match-error';
import { Formatter, Record, Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/cargo-workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ head: Suite, base: Schema.optionalKey(Suite) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const COUNTED = { name: 'kernel', digest: 'checked', threads: 'one', instructions: [100], cycles: [100], p_cycles: [98] };
const SOURCES = {
    '.gitignore': '/target/\n/.artifacts/\n/.bin/\n/.cache/\n/node_modules/\n',
    'Cargo.toml': '[workspace]\nmembers = ["benchmarks/*"]\nresolver = "3"\n',
    'benchmarks/kernels/Cargo.toml': `[package]\nname = "kernels"\nedition = "2024"\npublish = false\nautobenches = false\n${['timing', 'counters'].map((name) => `\n[[bench]]\nname = "${name}"\nharness = false\n`).join('')}`,
    'benchmarks/kernels/src/lib.rs': '',
    'benchmarks/kernels/benches/counters.rs': 'fn main() {\n    let args: Vec<String> = std::env::args().collect();\n    let output = args.iter().position(|arg| arg == "--output").unwrap() + 1;\n    std::fs::copy(concat!("reports/", env!("CARGO_CRATE_NAME"), ".json"), &args[output]).unwrap();\n}\n',
    'benchmarks/kernels/benches/timing.rs':
        'fn main() {\n    let folder = std::path::PathBuf::from(std::env::var("CRITERION_HOME").unwrap()).join("kernel/easy/new");\n    std::fs::create_dir_all(&folder).unwrap();\n    for report in ["benchmark.json", "sample.json"] { std::fs::copy(std::path::Path::new("reports").join(report), folder.join(report)).unwrap(); }\n}\n',
    'reports/counters.json': Formatter.formatJson([COUNTED]),
    'reports/benchmark.json': '{"group_id":"kernel","function_id":"easy","value_str":null,"throughput":null,"full_id":"kernel/easy","directory_name":"kernel/easy","title":"kernel/easy"}',
    'reports/sample.json': '{"sampling_mode":"Linear","iters":[2.0,4.0,8.0],"times":[20.0,44.0,96.0]}',
};

const it = test.extend('measured', async ({ workspace, cargo }) => {
    const sysroot = execFileSync(...workspace.spawned('rustc', ['--print', 'sysroot'], { encoding: 'utf-8' })).trim();
    vi.stubEnv('RUSTC', join(sysroot, 'bin', platform === 'win32' ? 'rustc.exe' : 'rustc'));
    const graph = await workspace
        .write(SOURCES)
        .commands(Record.fromIterableWith(['npm', 'npx', 'pnpm'], (name) => [name, 'exit 0'] as const))
        .graph(rust);
    cargo('generate-lockfile');
    const git = workspace.committed();
    const task = { graph, project: 'kernels', target: 'bench' };
    const { outputDir } = await workspace.targetOptions(bench.options, task);
    const reports = join(workspace.root, outputDir);
    return {
        sha: git('rev-parse', 'HEAD').toString().trim(),
        reports: () => readdirSync(reports).toSorted(),
        report: (name: string) => decodeReport(readFileSync(join(reports, `${name}.json`), 'utf-8')),
        run: (configuration?: string, overrides: object = {}) => workspace.execute(bench, { ...task, ...(configuration !== undefined && { configuration }) }, { base: 'main', ...overrides }),
    };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('bench executor', () => {
    it('keeps only the report of the latest run', async ({ measured }) => {
        await measured.run('counters');
        const counted = measured.reports();

        await measured.run('timing');

        expect([counted, measured.reports()]).toStrictEqual([['counters.json'], ['timing.json']]);
    });

    it('divides each tree’s own Criterion measurements by their iteration counts', async ({ workspace, measured }) => {
        workspace.write({ 'reports/sample.json': '{"sampling_mode":"Linear","iters":[3,4,8],"times":[24,44,104]}' });
        await measured.run('timing');

        const { base, head } = measured.report('timing');

        expect([base?.host?.commit, ...[base, head].flatMap((suite) => suite?.benchmarks.map(({ name, metrics }) => [name, new Set(metrics['wall_ns']?.rounds?.map(String))]))]).toStrictEqual([measured.sha, ['kernel/easy', new Set(['10,11,12'])], ['kernel/easy', new Set(['8,11,13'])]]);
    });

    it.for([
        { case: 'two percent more instructions', changed: { 'reports/counters.json': Formatter.formatJson([{ ...COUNTED, instructions: [102] }]) }, refusal: /instructions/v },
        { case: 'a one-thread run with 97 of 100 cycles on performance cores', changed: { 'reports/counters.json': Formatter.formatJson([{ ...COUNTED, p_cycles: [97] }]) }, refusal: /P-core residency/v },
    ])('refuses $case against the merge base', async ({ changed, refusal }, { workspace, measured }) => {
        workspace.write(changed);

        await expect(measured.run('counters')).rejects.toSatisfy(matchError(refusal));
    });

    it('counts a pooled run on any mix of cores', async ({ workspace, measured }) => {
        workspace.write({ 'reports/counters.json': Formatter.formatJson([{ ...COUNTED, threads: 'pool', p_cycles: [50] }]) });

        const result = await measured.run('counters');
        const { base, head } = measured.report('counters');

        expect(result).toMatchObject({ success: true });
        expect([base, head].map((side) => side?.benchmarks.map(({ metrics }) => new Set(metrics['p_core_ratio']?.samples)))).toStrictEqual([[new Set([0.98])], [new Set([0.5])]]);
    });

    it('compares Criterion timing of the head with the merge base by default', async ({ measured }) => {
        await expect(measured.run()).resolves.toMatchObject({ success: true });
        expect(measured.report('timing').base?.host?.commit).toBe(measured.sha);
    });
});
