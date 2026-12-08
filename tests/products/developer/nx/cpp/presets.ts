import { Record, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const presets = (configurations: Readonly<Record<string, Readonly<Record<string, unknown>>>>, extra: Readonly<Record<string, unknown>> = {}) =>
    Schema.encodeSync(Json)({
        version: 10,
        configurePresets: Record.collect(configurations, (name, cacheVariables) => ({ name, generator: 'Ninja', binaryDir: `\${sourceDir}/build/\${presetName}`, cacheVariables })),
        buildPresets: Record.keys(configurations).map((name) => ({ name, configurePreset: name })),
        testPresets: Record.keys(configurations).map((name) => ({ name, configurePreset: name })),
        workflowPresets: Record.keys(configurations).map((name) => ({ name, steps: ['configure', 'build', 'test'].map((type) => ({ type, name })) })),
        ...extra,
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { presets };
