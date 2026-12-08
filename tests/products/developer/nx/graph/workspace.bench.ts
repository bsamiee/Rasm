import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { env, execPath, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import { Workspace } from '@rasm/testing/workspace';
import { type Array, Option, Schema } from 'effect';
import { nxProjectGraph } from 'nx/src/project-graph/nx-deps-cache';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const AFFECTED_PROBE_FILE = 'libs/typescript/data/format/package.json';
const LEAF_SPECS: readonly { readonly project: string; readonly preferred: Array.NonEmptyReadonlyArray<string>; readonly platforms?: readonly NodeJS.Platform[] }[] = [
    { project: '@rasm/telemetry', preferred: ['build', 'build--tsc'] },
    { project: 'rasm_dependency_graph', preferred: ['check', 'check--clippy'] },
    { project: 'Rasm.Telemetry.Api', preferred: ['build', 'build--dotnet'] },
    { project: 'rasm-telemetry', preferred: ['check', 'check--mypy'] },
    { project: 'NxSwift', preferred: ['build', 'build--swift-build'], platforms: ['darwin'] },
];

// --- [MODELS] --------------------------------------------------------------------------

const GraphSnapshot = Schema.fromJsonString(Schema.Struct({ nodes: Schema.Record(Schema.String, Schema.Struct({ data: Schema.Struct({ targets: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) }) })) }));

// --- [SERVICES] ------------------------------------------------------------------------

const NX = fileURLToPath(import.meta.resolve('nx/bin/nx'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const nx = (...args: readonly string[]) => execFileSync(...Workspace.spawned(execPath, [NX, ...args], { cwd: workspaceRoot, env: { ...env, NX_DAEMON: 'false', NX_TUI: 'false', NX_NO_CLOUD: 'true' }, stdio: ['ignore', 'pipe', 'pipe'] }));

const resolveLeafTargets = (): readonly string[] => {
    const cached = Option.flatMap(Option.liftThrowable((path: string) => readFileSync(path, 'utf-8'))(resolve(workspaceRoot, nxProjectGraph)), Schema.decodeOption(GraphSnapshot));
    return LEAF_SPECS.filter(({ platforms }) => platforms === undefined || platforms.includes(platform)).map(({ project, preferred }) => {
        const targets = Option.getOrUndefined(cached)?.nodes[project]?.data.targets;
        const target = (targets === undefined ? undefined : preferred.find((candidate) => candidate in targets)) ?? preferred[0];
        return `${project}:${target}`;
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('workspace graph', () => {
    it('times nx show projects over a warm plugin cache with the daemon off', ({ bench }) => bench('nx show projects, warm', () => nx('show', 'projects', '--json')).run({ iterations: 10, warmupIterations: 2 }));

    it('times nx show projects --affected for a single leaf file with the daemon off', ({ bench }) => bench('nx show projects --affected, warm', () => nx('show', 'projects', '--affected', `--files=${AFFECTED_PROBE_FILE}`, '--json')).run({ iterations: 10, warmupIterations: 2 }));
});

describe.for(resolveLeafTargets())('workspace task %s', (task) => {
    it('compares cached restore against uncached execution', ({ bench }) =>
        bench.compare(
            bench(`nx run ${task}, cached`, () => nx('run', task)),
            bench(`nx run ${task}, uncached`, () => nx('run', task, '--skip-nx-cache')),
            { iterations: 5, warmupIterations: 1 },
        ));
});
