import { parse, posix } from 'node:path';
import { Formatter, Record, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const msbuildReport = (projects: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown> & { readonly evaluated?: Record.ReadonlyRecord<string, unknown> }>) =>
    Formatter.formatJson({
        nodes: Record.toEntries(projects).map(([file, { evaluated, ...node }]) => ({
            file,
            name: parse(file).name,
            projectType: 'library',
            language: 'C#',
            platform: 'AnyCPU',
            targetExt: '.dll',
            evaluated: { configuration: 'Debug', outputs: [], documents: [], packed: '', platforms: [], ...evaluated },
            artifacts: '.artifacts/dotnet',
            assets: posix.join(posix.dirname(file), 'obj/project.assets.json'),
            ...Struct.Record(['test', 'packable', 'publishable', 'portable'], false),
            ...Struct.Record(['testHost', 'benchHost', 'version', 'releases'], null),
            ...Struct.Record(['testResults', 'artifactsName'], ''),
            ...Struct.Record(['inputs', 'testInputs', 'assemblies', 'imports', 'bases', 'packages', 'locks', 'restored', 'nativeContent', 'boundLibraries', 'testPackages', 'environment', 'runtime', 'externalPaths'], []),
            ...Struct.Record(['nativeAssets', 'checks', 'workloads', 'platforms', 'nativeRuntimes', 'publishRuntimes', 'benchmarks', 'declared', 'implicit', 'references'], []),
            lookups: Struct.Record(['missing', 'present', 'variables'], []),
            ...node,
        })),
        solutions: {},
        failures: [],
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { msbuildReport };
