import plugin from '@rasm/nx-dotnet';
import { bench } from '@rasm/nx-dotnet/executors/bench/executor';
import { Record } from 'effect';
import { describe, expect } from 'vitest';
import { test } from '#/analyzer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RHINO = {
    projectType: 'application',
    benchHost: 'rhino',
    evaluated: { configuration: 'Headless' },
    benchmarks: [
        { configuration: 'Headless', framework: 'net10.0', platform: '', arguments: [], suite: '' },
        { configuration: 'Interface', framework: 'net10.0', platform: '', arguments: ['--anyCategories', 'Interface'], suite: 'Interface' },
    ],
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-dotnet bench inference', () => {
    test('infers bench executor with metadata.host, ecosystem routing, and Rhino profiles without unapproved tags', async ({ workspace, report }) => {
        const graph = await workspace
            .write({
                'benchmarks/Core/Core.csproj': '<Project />',
                'benchmarks/Metal/Metal.csproj': '<Project />',
                'benchmarks/Rhino/Rhino.csproj': '<Project />',
                ...report({
                    'benchmarks/Core/Core.csproj': { projectType: 'application', benchmarks: [{ configuration: 'Release', framework: 'net10.0', platform: '', arguments: [], suite: '' }] },
                    'benchmarks/Metal/Metal.csproj': { projectType: 'application', benchHost: 'metal', benchmarks: [{ configuration: 'Release', framework: 'net10.0', platform: '', arguments: [], suite: '' }] },
                    'benchmarks/Rhino/Rhino.csproj': RHINO,
                }),
            })
            .graph(plugin);

        const hostOf = (name: string): unknown => graph.nodes[name]?.data.metadata?.['host'];
        const [coreOptions, metalOptions, rhinoOptions] = await Promise.all([
            workspace.targetOptions(bench.options, { graph, project: 'Core', target: 'bench' }),
            workspace.targetOptions(bench.options, { graph, project: 'Metal', target: 'bench' }),
            workspace.targetOptions(bench.options, { graph, project: 'Rhino', target: 'bench' }),
        ]);

        expect({
            core: { tags: graph.nodes['Core']?.data.tags, host: hostOf('Core'), executor: graph.nodes['Core']?.data.targets?.['bench']?.executor, options: coreOptions, configs: Record.keys(graph.nodes['Core']?.data.targets?.['bench']?.configurations ?? {}).toSorted() },
            metal: { tags: graph.nodes['Metal']?.data.tags, host: hostOf('Metal'), options: metalOptions, configs: Record.keys(graph.nodes['Metal']?.data.targets?.['bench']?.configurations ?? {}).toSorted() },
            rhino: { tags: graph.nodes['Rhino']?.data.tags, host: hostOf('Rhino'), options: rhinoOptions, configs: Record.keys(graph.nodes['Rhino']?.data.targets?.['bench']?.configurations ?? {}).toSorted() },
        }).toMatchObject({
            core: {
                tags: ['bench:headless'],
                host: undefined,
                executor: '@rasm/nx-dotnet:bench',
                options: { project: 'benchmarks/Core/Core.csproj', configuration: 'Release', frameworks: ['net10.0'], outputDir: '.artifacts/dotnet/bench/Core' },
                configs: ['analysis', 'paired', 'proxy', 'release', 'simd', 'smoke', 'trace', 'update', 'update-force'],
            },
            metal: { tags: ['bench:host'], host: 'metal', options: { project: 'benchmarks/Metal/Metal.csproj', frameworks: ['net10.0'], outputDir: '.artifacts/dotnet/bench/Metal', benchHost: 'metal' }, configs: ['analysis', 'paired', 'proxy', 'release', 'smoke', 'trace', 'update', 'update-force'] },
            rhino: {
                tags: ['bench:host'],
                host: 'rhino',
                options: { project: 'benchmarks/Rhino/Rhino.csproj', configuration: 'Headless', suite: 'Rhino', frameworks: ['net10.0'], outputDir: '.artifacts/dotnet/bench/Rhino', benchHost: 'rhino' },
                configs: ['analysis', 'headless', 'interface', 'paired', 'proxy', 'smoke', 'trace', 'update', 'update-force'],
            },
        });
    });
});
