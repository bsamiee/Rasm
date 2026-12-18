import rust from '@rasm/nx-rust';
import { describe, expect } from 'vitest';
import { test } from '#/rust-workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const durable = {
    'Cargo.toml': '[workspace]\nmembers = ["benchmarks/bench_fixture"]\nresolver = "3"\n',
    'benchmarks/bench_fixture/Cargo.toml':
        '[package]\nname = "bench-fixture"\nedition = "2024"\npublish = false\nautobenches = false\n\n[lib]\nbench = false\n\n[package.metadata.nx]\nhost = "metal"\n\n[[bench]]\nname = "timing"\nharness = false\n\n[[bench]]\nname = "alloc"\nharness = false\n\n[[bench]]\nname = "counters"\nharness = false\n\n[[bench]]\nname = "paired"\nharness = false\n',
    'benchmarks/bench_fixture/src/lib.rs': '',
    'benchmarks/bench_fixture/benches/timing.rs': '',
    'benchmarks/bench_fixture/benches/alloc.rs': '',
    'benchmarks/bench_fixture/benches/counters.rs': '',
    'benchmarks/bench_fixture/benches/paired.rs': '',
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('bench inference', () => {
    test('infers durable bench executor, host metadata, and harness configurations for instrumented bench targets', async ({ workspace }) => {
        const graph = await workspace.write(durable).graph(rust);

        expect(graph.nodes['bench_fixture']?.data).toMatchObject({
            tags: ['bench:host'],
            metadata: { host: 'metal' },
            targets: {
                bench: {
                    executor: '@rasm/nx-rust:bench',
                    parallelism: false,
                    options: { profile: 'counts' },
                    configurations: {
                        update: { updateBaseline: true },
                        'update-force': { updateBaseline: true, forceBaselineReset: true },
                        smoke: { profile: 'smoke' },
                        alloc: { profile: 'alloc' },
                        'update-alloc': { profile: 'alloc', updateBaseline: true },
                        counters: { profile: 'counters' },
                        paired: { profile: 'paired' },
                    },
                },
            },
        });
    });

    test('keeps ordinary unmanaged Cargo bench targets on the Cargo runner', async ({ workspace }) => {
        const graph = await workspace.write({ 'Cargo.toml': '[package]\nname = "legacy"\nedition = "2024"\npublish = false\n[[bench]]\nname = "kernel"\n', 'src/lib.rs': '', 'benches/kernel.rs': '' }).graph(rust);

        expect(graph.nodes['legacy']?.data).toMatchObject({ tags: ['bench:headless'], targets: { bench: { executor: '@rasm/nx-rust:cargo', options: { commands: [{ args: ['bench', '--locked', '--benches'] }] } } } });
    });
});
