import { posix } from 'node:path';
import { createProjectFileMapUsingProjectGraph, type ProjectGraph, type TargetConfiguration } from '@nx/devkit';
import { NxError } from '@rasm/nx/errors';
import { Effect, Record } from 'effect';
import { Invalidation } from '#/nx/invalidation';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ECOSYSTEMS = ['typescript', 'python', 'rust', 'dotnet', 'cpp', 'swift'] as const;
const SPECIAL_PROBES = ['LeafSource', 'SharedLib', 'Manifest', 'TestFile', 'Readme', 'BenchOnlyEdit', 'TestOnlyEdit', 'SharedFile'] as const;
const LAYOUT = { testRoot: 'tests', sharedFile: { ecosystem: 'typescript', project: '@rasm/color', file: 'libs/typescript/graphics/color/color.ts' } } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const ProbeFixture = {
    layout: LAYOUT,
    graph: (projects: Record.ReadonlyRecord<string, { readonly root: string; readonly technology: string; readonly files: readonly string[]; readonly targets: Record.ReadonlyRecord<string, Pick<TargetConfiguration, 'inputs' | 'dependsOn' | 'outputs'>>; readonly uses?: readonly string[] }>) => {
        const held = Record.map(projects, ({ root, files }) => files.map((file) => ({ file: posix.join(root, file), hash: file })));
        const projectGraph: ProjectGraph = {
            nodes: Record.map(projects, ({ root, technology, targets }, name) => ({ name, type: 'lib', data: { root, metadata: { technologies: [technology] }, targets: Record.map(targets, (target) => ({ executor: 'nx:noop', cache: true, ...target })) } })),
            dependencies: Record.map(projects, ({ uses = [] }, source) => uses.map((target) => ({ source, target, type: 'static' }))),
        };
        return { graph: projectGraph, files: held, written: { 'package.json': '{"name":"repo","private":true}', ...Record.fromIterableWith(Record.values(held).flat(), ({ file }) => [file, '']) } };
    },
    select: (projectGraph: ProjectGraph) =>
        Effect.tryPromise({ try: () => createProjectFileMapUsingProjectGraph(projectGraph), catch: NxError.from({ _tag: 'Unavailable' }, 'workspace file map') }).pipe(
            Effect.map((files) => Invalidation.select(projectGraph, files, LAYOUT)),
            Effect.filterOrFail(
                (probes) => ECOSYSTEMS.every((ecosystem) => probes.some((probe) => 'ecosystem' in probe && probe.ecosystem === ecosystem)) && SPECIAL_PROBES.every((tag) => probes.some(({ _tag }) => _tag === tag)),
                (probes) =>
                    NxError.of(
                        {
                            _tag: 'Missing',
                            expected: 'cache invalidation probes for every ecosystem and specialized probe case',
                            searched: probes.map((probe) => `${probe._tag}:${'ecosystem' in probe ? `${probe.ecosystem}:` : ''}${probe.file}`),
                        },
                        'cache:invalidation',
                    ),
            ),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProbeFixture };
