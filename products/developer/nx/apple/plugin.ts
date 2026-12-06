import { platform } from 'node:process';
import { type CreateNodesResultArray, DependencyType, getOutputsForTargetAndConfiguration, type ProjectConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { globWithWorkspaceContext, mergeTargetConfigurations } from '@nx/devkit/internal';
import { infer } from '@rasm/nx/inference';
import { spawn } from '@rasm/nx/runtime';
import { Array, Cause, Config, Effect, FileSystem, Glob, Predicate, Record, Result, Struct } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { swiftPackages } from '#/swift-package';
import { FILES, xcodeContainers, xcodePart } from '#/xcode-project';

// --- [OPERATIONS] ----------------------------------------------------------------------

const findProducers = (projects: Readonly<Record<string, ProjectConfiguration>>, buildFiles: readonly { readonly source: string; readonly at: string }[]) => {
    const declared = Record.collect(projects, (name, data) =>
        Record.collect(
            Record.filter(data.targets ?? {}, ({ outputs }) => outputs !== undefined),
            (target, { configurations = {} }) => ({ name, data, target, configurations }),
        ),
    ).flat();
    const outputs = declared.flatMap(({ name, data, target, configurations }) =>
        [{}, ...Record.keys(configurations).map((configuration) => ({ configuration }))]
            .flatMap((selected) => getOutputsForTargetAndConfiguration({ project: name, target, ...selected }, {}, { name, type: 'lib', data }))
            .filter((output) => !output.startsWith('!'))
            .map((output) => ({ root: data.root, output, covering: Glob.make(`${output}{,/**}`, { dot: true }) })),
    );
    return buildFiles.flatMap(({ source, at }) => Array.dedupe(outputs.filter(({ output, covering }) => Glob.match(covering, at) || ancestorDirectories(output).includes(at)).map(Struct.get('root'))).map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })));
};

const pruneExclusions = (inputs: NonNullable<TargetConfiguration['inputs']>) => {
    const [named, excluded] = Array.partition(inputs.filter(Predicate.isString), (input) => (input.startsWith('!') ? Result.fail(input) : Result.succeed(input)));
    const held = new Set(named.flatMap((input) => [input, ...ancestorDirectories(input)]));
    const pruned = new Set<(typeof inputs)[number]>(excluded.filter((input) => held.has(input.slice(1).replace(/\/\*\*\/\*$/u, ''))));
    return Array.dedupe(inputs.filter((input) => !pruned.has(input)));
};

const assemble = ([root, group]: readonly [string, Array.NonEmptyReadonlyArray<ReturnType<typeof xcodePart>>]): CreateNodesResultArray[number] => {
    const [{ name, file }] = group;
    const [manifest] = group.flatMap((part) => Array.fromNullishOr(part.manifest));
    const stated = group.flatMap(({ technology, targets }) => Record.collect(targets, (target, row) => ({ target, row: mergeTargetConfigurations(row, { metadata: { technologies: [technology] } }) })));
    const targets = Record.map(Array.groupBy(stated, Struct.get('target')), (rows) => {
        const { inputs, ...merged } = rows.reduce<TargetConfiguration>((held, { row }) => mergeTargetConfigurations(row, held, undefined, undefined, undefined, false), {});
        return inputs === undefined ? merged : { ...merged, inputs: [...pruneExclusions(inputs), { runtime: 'swift -print-target-info | plutil -extract compilerVersion raw - && xcrun --show-sdk-build-version' }, 'platform'] };
    });
    const release = manifest === undefined ? {} : { release: { version: { versionActionsOptions: { manifest } } } };
    const technologies = Array.dedupe(group.map(Struct.get('technology')));
    return [
        file,
        { projects: { [root]: { name, metadata: { technologies }, tags: [`os:${platform}`, ...technologies.map((technology) => `technology:${technology}`)], ...release, targets: { ...targets, ...(manifest !== undefined && { 'attach--gh': { inputs: [{ dependentTasksOutputFiles: '**/*.{dmg,zip}' }] } }) } } } },
    ];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { createNodes, createDependencies } = infer(import.meta.url, FILES, function* (files, workspace) {
    if (platform !== 'darwin') {
        return [];
    }
    const { workspaceRoot, forEach, link } = workspace;
    const fs = yield* FileSystem.FileSystem;
    const manifests = (yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, ['**/Package.swift']))).toSorted();
    const developer = yield* Effect.firstSuccessOf([Config.String('DEVELOPER_DIR'), fs.readLink('/var/db/xcode_select_link'), Effect.map(spawn(['xcode-select', '--print-path'], { cwd: workspaceRoot }), (at) => at.trim())]).pipe(Effect.tap(fs.access), Effect.option);
    const containers = yield* xcodeContainers(workspace, files, manifests, developer);
    const packages = yield* swiftPackages(workspace, manifests, developer, containers);
    const parts = [...packages.parts, ...containers.map((container) => xcodePart(workspace, container, packages))];
    const [named, conflicts] = Array.partition(Record.toEntries(Array.groupBy(parts, Struct.get('root'))), (group) => (group[1].every(({ name }) => name === group[1][0].name) ? Result.succeed(group) : Result.fail(group)));
    yield* Effect.forEach(conflicts, ([root, group]) => forEach([group[0].file], () => Effect.fail(new Cause.UnknownError(root, `${root} holds projects named ${group.map(Struct.get('name')).join(' and ')}`))), { discard: true });
    const buildFiles = containers.flatMap(({ root, buildFiles: built }) => built.map((at) => ({ source: root, at })));
    yield* link((context) => (buildFiles.length === 0 ? packages.edges : [...packages.edges, ...findProducers(context.projects, buildFiles)]));
    return named.map(assemble);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { createDependencies, createNodes };
