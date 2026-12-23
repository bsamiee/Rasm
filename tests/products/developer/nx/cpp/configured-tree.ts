import { posix } from 'node:path';
import cpp from '@rasm/nx-cpp';
import { runCmake } from '@rasm/nx-cpp/executors/cmake/executor';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const configure =
    (workspace: Workspace) =>
    async (
        files: Readonly<Record<string, string>>,
        { presets = { default: {} }, stated = {}, folder = '.', options }: { readonly presets?: Readonly<Record<string, Readonly<Record<string, unknown>>>>; readonly stated?: Readonly<Record<string, unknown>>; readonly folder?: string; readonly options?: Parameters<NonNullable<typeof cpp.createNodes>[1]>[1] } = {},
    ) => {
        const stepped = Record.keys(presets).map((name) => ({ name, configurePreset: name }));
        const document = {
            version: 10,
            configurePresets: Record.collect(presets, (name, cacheVariables) => ({ name, generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}', cacheVariables })),
            buildPresets: stepped,
            testPresets: stepped,
            workflowPresets: Record.keys(presets).map((name) => ({ name, steps: ['configure', 'build', 'test'].map((type) => ({ type, name })) })),
            ...stated,
        };
        const graph = await workspace.write(Record.mapKeys({ 'CMakePresets.json': Formatter.formatJson(document), ...files }, (file) => posix.join(folder, file))).graph(cpp, options);
        await Promise.all(Record.keys(Record.filter(graph.nodes, ({ data }) => data.targets?.['configure'] !== undefined)).map((project) => workspace.execute(runCmake, { graph, project, target: 'configure' }).then(({ result }) => (result.success ? undefined : Promise.reject(new Error(result.terminalOutput))))));
        return workspace.graph(cpp, options);
    };

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('configured', ({ workspace }) => configure(workspace)).extend('fileConfigured', { scope: 'file' }, ({ fileWorkspace }) => configure(fileWorkspace));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
