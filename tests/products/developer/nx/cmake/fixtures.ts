import type { ProjectGraph } from '@nx/devkit';
import { createDependencies, createNodes } from '@rasm/nx-cmake';
import { environment, outputs, targetOptions, taskGraph, type Workspace } from '@rasm/testing/nx';
import { Effect, Record, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { createTaskHasher } from 'nx/src/hasher/create-task-hasher';

// --- [CONSTANTS] -----------------------------------------------------------------------

const cmake = { createNodes, createDependencies };

// --- [MODELS] --------------------------------------------------------------------------

const Commands = Schema.Struct({ commands: Schema.Array(Schema.Struct({ command: Schema.String })) }).annotate({ description: 'The commands of a target, each running under environment.cmake after a -- word' });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TREES]

const preset = (name: string, stated: Record.ReadonlyRecord<string, unknown> = {}) => ({ name, generator: 'Ninja', binaryDir: `\${sourceDir}/build/\${presetName}`, ...stated });

const workflows = (...names: readonly string[]) => names.map((name) => ({ name, steps: [{ type: 'configure', name }] }));

const presets = (configurePresets: readonly { readonly name: string }[], stated: Record.ReadonlyRecord<string, unknown> = {}) => JSON.stringify({ version: 10, configurePresets, workflowPresets: workflows(...configurePresets.map(({ name }) => name)), ...stated });

const root = (...members: readonly string[]) => ({ 'CMakeLists.txt': `cmake_minimum_required(VERSION 4.5)\nproject(Fixture LANGUAGES CXX)\n${members.map((member) => `add_subdirectory(${member})\n`).join('')}` });

const library = (name: string, ...calls: readonly string[]) => ({
    [`${name}/CMakeLists.txt`]: `project(${name} LANGUAGES CXX)\n${calls.map((call) => `${call}\n`).join('')}add_library(${name} STATIC ${name}.cpp)\n`,
    [`${name}/${name}.cpp`]: `int ${name}() { return 1; }\n`,
});

// --- [TARGETS]

const buildFolders = (graph: ProjectGraph, project: string) => [undefined, ...Record.keys(graph.nodes[project]?.data.targets?.['build--cmake']?.configurations ?? {})].flatMap((configuration) => outputs(graph, project, 'build--cmake', configuration));

const commands = (graph: ProjectGraph, project: string, target: string) =>
    Effect.promise(() => targetOptions(Commands, graph, project, target)).pipe(
        Effect.map(({ commands: stated }) => stated.map(({ command }) => command.slice(command.indexOf(' -- ') + ' -- '.length))),
        Effect.runPromise,
    );

// --- [HASHES]

const hash = (workspace: Workspace, graph: ProjectGraph, project: string, target: string, set: Record.ReadonlyRecord<string, string> = {}) => {
    const tasks = taskGraph(graph, [project], [target]);
    return Effect.fromNullishOr(tasks.tasks[`${project}:${target}`]).pipe(
        Effect.flatMap((task) => Effect.promise(() => createTaskHasher(graph, readNxJson(workspace.root)).hashTask(task, tasks, environment(workspace.root, set)))),
        Effect.map(({ value }) => value),
        Effect.runPromise,
    );
};

const rerun = (workspace: Workspace, target: string, projects: readonly string[], edit: () => unknown, set: Record.ReadonlyRecord<string, string> = {}) =>
    Effect.gen(function* () {
        const read = Effect.promise(() => workspace.graph(cmake)).pipe(Effect.flatMap((graph) => Effect.forEach(projects, (project) => Effect.promise(() => hash(workspace, graph, project, target, set)))));
        const before = yield* read;
        edit();
        const after = yield* read;
        return projects.filter((_, index) => before[index] !== after[index]);
    }).pipe(Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export { buildFolders, cmake, commands, hash, library, preset, presets, rerun, root, workflows };
