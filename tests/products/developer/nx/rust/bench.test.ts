import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import rust from '@rasm/nx-rust';
import { bench } from '@rasm/nx-rust/executors/bench/executor';
import { Suite } from '@rasm/nx/benchmark/suite';
import { refused } from '@rasm/testing/nx/refused';
import { Schema } from 'effect';
import { describe, expect, vi } from 'vitest';
import { test } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sources = {
    '.gitignore': '/target/\n/.artifacts/\n/node_modules/\n/.nx/\n/.cargo-home/\n',
    'Cargo.toml':
        '[package]\nname = "bench-fixture"\nedition = "2024"\npublish = false\nautobenches = false\n\n[lib]\nbench = false\n\n[package.metadata.nx]\nhost = "metal"\n\n[[bench]]\nname = "timing"\nharness = false\n\n[[bench]]\nname = "alloc"\nharness = false\n\n[[bench]]\nname = "counters"\nharness = false\n\n[[bench]]\nname = "paired"\nharness = false\n',
    'src/lib.rs': '',
    'benches/timing.rs': [
        'fn main() {',
        '    if std::env::args().any(|arg| arg == "--test") { return; }',
        '    let root = std::path::PathBuf::from(std::env::var("CRITERION_HOME").unwrap());',
        '    let folder = root.join("sanitized/new");',
        '    std::fs::create_dir_all(&folder).unwrap();',
        '    std::fs::write(folder.join("benchmark.json"), r#"{"full_id":"kernel / easy"}"#).unwrap();',
        '    std::fs::write(folder.join("sample.json"), r#"{"iters":[2,4,8,16,32,64],"times":[20,40,80,160,320,640]}"#).unwrap();',
        '}',
    ].join('\n'),
    'benches/alloc.rs': [
        'fn main() {',
        '    let leaked = std::env::var("FIXTURE_LEAK").unwrap_or("0".to_string());',
        '    let output = format!(r#"[{{"name":"kernel","digest":"checked","alloc_count":[3],"alloc_bytes":[32],"peak_bytes":[32],"curr_bytes":[{}]}}]"#, leaked);',
        '    std::fs::write(std::env::var("RASM_BENCH_OUTPUT").unwrap(), output).unwrap();',
        '}',
    ].join('\n'),
    'benches/counters.rs': [
        'fn main() {',
        '    let count = std::env::var("FIXTURE_INSTRUCTIONS").unwrap_or("100".to_string());',
        '    let samples = vec![count; 10].join(",");',
        '    let output = format!(r#"[{{"name":"kernel","digest":"checked","instructions":[{}],"cycles":[50],"phys_footprint":[1000]}}]"#, samples);',
        '    std::fs::write(std::env::var("RASM_BENCH_OUTPUT").unwrap(), output).unwrap();',
        '}',
    ].join('\n'),
    'benches/paired.rs': [
        'fn main() {',
        '    let args: Vec<String> = std::env::args().collect();',
        '    if args[1] == "list" { println!("kernel"); return; }',
        '    assert_eq!(&args[1], "compare");',
        '    assert!(std::path::Path::new(&args[2]).is_file());',
        '    let path = args.iter().position(|arg| arg == "--dump").unwrap();',
        '    let folder = std::path::PathBuf::from(&args[path + 1]);',
        '    let value = std::env::var("FIXTURE_PAIRED").unwrap_or("1000".to_string());',
        String.raw`    let row = format!("1000,{},100\n", value);`,
        '    std::fs::write(folder.join("kernel.csv"), row.repeat(500)).unwrap();',
        '}',
    ].join('\n'),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('benchmark inference and execution', () => {
    test.beforeEach(({ workspace }) => vi.stubEnv('CARGO_HOME', join(workspace.root, '.cargo-home')));

    test.afterEach(() => vi.unstubAllEnvs());

    test('isolates instrumented profiles, decodes Criterion per-operation timings, records the first gated run as baseline, gates zero retained bytes, and refuses a loosened git ratchet', { timeout: 120_000 }, async ({ workspace }) => {
        const graph = await workspace.write(sources).graph(rust, { baselinesPath: 'baselines', ledgerPath: 'ledger/decision.tsv' });
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        workspace.committed();

        expect(graph.nodes['bench_fixture']?.data).toMatchObject({
            tags: ['bench:host'],
            metadata: { host: 'metal' },
            targets: {
                bench: {
                    executor: '@rasm/nx-rust:bench',
                    cache: false,
                    parallelism: false,
                    options: { baselinesDir: 'baselines', ledgerPath: 'ledger/decision.tsv', profile: 'timing' },
                    configurations: {
                        smoke: { profile: 'smoke' },
                        update: { updateBaseline: true },
                        alloc: { profile: 'alloc' },
                        'update-alloc': { profile: 'alloc', updateBaseline: true },
                        counters: { profile: 'counters' },
                        paired: { profile: 'paired' },
                        'paired-baseline': { profile: 'paired-baseline' },
                    },
                },
            },
        });

        const task = { graph, project: 'bench_fixture', target: 'bench' };
        const baseline = (name: string) => Suite.resolvePath({ directory: join(workspace.root, 'baselines'), ecosystem: 'rust', suite: `bench_fixture-${name}` });
        const timing = baseline('timing');
        const alloc = baseline('alloc');
        const smoke = await workspace.execute(bench, { ...task, configuration: 'smoke' });
        const smokeUpdated = existsSync(timing);
        const created = await workspace.execute(bench, task);
        const createdFile = existsSync(timing);
        const updated = await workspace.execute(bench, { ...task, configuration: 'update' });
        const decoded = Schema.decodeSync(Schema.fromJsonString(Suite))(readFileSync(timing, 'utf-8'));
        const updatedAlloc = await workspace.execute(bench, { ...task, configuration: 'update-alloc' });
        const updatedCounters = await workspace.execute(bench, { ...task, configuration: 'update-counters' });
        workspace.committed();
        const prior = readFileSync(alloc, 'utf-8');
        const steady = await workspace.execute(bench, { ...task, configuration: 'alloc' });
        vi.stubEnv('FIXTURE_LEAK', '1');
        const leaked = await workspace.execute(bench, { ...task, configuration: 'alloc' }).catch((error: unknown) => error);
        const loosened = await workspace.execute(bench, { ...task, configuration: 'update-alloc' }).catch((error: unknown) => error);
        vi.stubEnv('FIXTURE_LEAK', '0');
        vi.stubEnv('FIXTURE_INSTRUCTIONS', '102');
        const counterRegression = await workspace.execute(bench, { ...task, configuration: 'counters' }).catch((error: unknown) => error);

        expect({
            smoke: smoke.success,
            smokeUpdated,
            created: created.success,
            createdFile,
            updated: updated.success,
            updatedAlloc: updatedAlloc.success,
            updatedCounters: updatedCounters.success,
            steady: steady.success,
            decoded: decoded.benchmarks,
            leaked: refused(/zero-tolerance/u)(leaked),
            loosened: refused(/floor-guard rejected loosened benchmark baseline/u)(loosened),
            counterRegression: refused(/instructions/u)(counterRegression),
            unchanged: readFileSync(alloc, 'utf-8') === prior,
            recorded: readFileSync(join(workspace.root, 'ledger/decision.tsv'), 'utf-8').includes('zero-tolerance'),
        }).toStrictEqual({
            smoke: true,
            smokeUpdated: false,
            created: true,
            createdFile: true,
            updated: true,
            updatedAlloc: true,
            updatedCounters: true,
            steady: true,
            decoded: [{ name: 'kernel / easy', metrics: { time: { samples: [10, 10, 10, 10, 10, 10], unit: 'ns', polarity: 'lower', budget: 'latency' } } }],
            leaked: true,
            loosened: true,
            counterRegression: true,
            unchanged: true,
            recorded: true,
        });
    });

    test('captures the committed Tango binary, compares raw CSV samples, and refuses a dirty capture', { timeout: 120_000 }, async ({ workspace }) => {
        const graph = await workspace.write(sources).graph(rust, { ledgerPath: 'ledger/decision.tsv' });
        execFileSync(...workspace.spawned('cargo', ['generate-lockfile']));
        workspace.committed();
        const task = { graph, project: 'bench_fixture', target: 'bench' };
        const captured = await workspace.execute(bench, { ...task, configuration: 'paired-baseline' });
        const steady = await workspace.execute(bench, { ...task, configuration: 'paired' });
        vi.stubEnv('FIXTURE_PAIRED', '1500');
        const regressed = await workspace.execute(bench, { ...task, configuration: 'paired' }).catch((error: unknown) => error);
        const dirty = await workspace.execute(bench, { ...task, configuration: 'paired-baseline' }).catch((error: unknown) => error);

        expect({ captured: captured.success, steady: steady.success, regressed: refused(/regression/u)(regressed), dirty: refused(/clean committed/u)(dirty) }).toStrictEqual({ captured: true, steady: true, regressed: true, dirty: true });
    });

    test('keeps ordinary unmanaged Cargo bench targets on the Cargo runner', async ({ workspace }) => {
        const graph = await workspace
            .write({
                'Cargo.toml': '[package]\nname = "legacy"\nedition = "2024"\npublish = false\n[[bench]]\nname = "kernel"\n',
                'src/lib.rs': '',
                'benches/kernel.rs': '',
            })
            .graph(rust);

        expect(graph.nodes['legacy']?.data).toMatchObject({ tags: [], targets: { bench: { executor: '@rasm/nx-rust:cargo', options: { commands: [{ args: ['bench', '--locked', '--benches'] }] } } } });
    });
});
