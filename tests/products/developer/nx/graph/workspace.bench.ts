import { execFileSync } from 'node:child_process';
import { env, execPath, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { readCachedProjectGraph, workspaceRoot } from '@nx/devkit';
import { Workspace } from '@rasm/testing/nx/workspace';
import { Option, pipe, Record, Schema } from 'effect';
import { it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));
const LEAVES = { '@rasm/telemetry': 'build', rasm_dependency_graph: 'check', 'Rasm.Telemetry.Api': 'build', 'rasm-telemetry': 'check', NxSwift: 'build' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const nx = (...args: readonly string[]) => execFileSync(...Workspace.spawned(execPath, [NX, ...args], { cwd: workspaceRoot, env: { ...env, NX_DAEMON: 'false', NX_TUI: 'false', NX_NO_CLOUD: 'true' }, stdio: ['ignore', 'pipe', 'pipe'] }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it('times nx show projects over a warm plugin cache with the daemon off', ({ bench }) => bench('nx show projects, warm', () => nx('show', 'projects', '--json')).run({ iterations: 10, warmupIterations: 2 }));

it('times nx show projects --affected for a single leaf file with the daemon off', ({ bench }) => bench('nx show projects --affected, warm', () => nx('show', 'projects', '--affected', '--files=libs/typescript/data/format/package.json', '--json')).run({ iterations: 10, warmupIterations: 2 }));

it.for(
    pipe(readCachedProjectGraph(), ({ nodes }) =>
        Record.toEntries(LEAVES)
            .filter(([project]) => Option.match(Schema.decodeUnknownOption(Schema.Array(Schema.String))(nodes[project]?.data.metadata?.['platforms']), { onNone: () => true, onSome: (platforms) => platforms.includes(platform) }))
            .map(([project, target]) => `${project}:${target}`),
    ),
)('compares cached restore against uncached execution of %s', async (task, { bench }) => {
    await bench.compare(
        bench(`nx run ${task}, cached`, () => nx('run', task)),
        bench(`nx run ${task}, uncached`, () => nx('run', task, '--skip-nx-cache')),
        { iterations: 5, warmupIterations: 1 },
    );
});
