import { posix } from 'node:path';
import cpp from '@rasm/nx-cpp';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const configure =
    (workspace: Workspace) =>
    (
        files: Readonly<Record<string, string>>,
        {
            presets = { default: {} },
            overrides = {},
            folder = '.',
            options,
        }: { readonly presets?: Readonly<Record<string, Readonly<Record<string, unknown>>>>; readonly overrides?: Readonly<Record<string, unknown>>; readonly folder?: string; readonly options?: Parameters<NonNullable<typeof cpp.createNodes>[1]>[1] } = {},
    ) => {
        const stepped = Record.keys(presets).map((name) => ({ name, configurePreset: name }));
        const document = {
            version: 10,
            configurePresets: Record.collect(presets, (name, cacheVariables) => ({ name, generator: 'Ninja', binaryDir: '${sourceDir}/build/${presetName}', cacheVariables })),
            buildPresets: stepped,
            testPresets: stepped,
            workflowPresets: Record.keys(presets).map((name) => ({ name, steps: ['configure', 'build', 'test'].map((type) => ({ type, name })) })),
            ...overrides,
        };
        return workspace.write(Record.mapKeys({ 'CMakePresets.json': Formatter.formatJson(document), ...files }, (file) => posix.join(folder, file))).graph(cpp, options);
    };

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it.extend('graphed', ({ workspace }) => configure(workspace)).extend('fileGraphed', { scope: 'file' }, ({ fileWorkspace }) => configure(fileWorkspace));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
