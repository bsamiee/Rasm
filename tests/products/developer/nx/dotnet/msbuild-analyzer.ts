import { join, parse, posix } from 'node:path';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it
    .extend(
        'projectFile',
        () =>
            ({ references = [], properties = [], items = [] }: { readonly references?: readonly string[]; readonly properties?: readonly string[]; readonly items?: readonly string[] } = {}) =>
                `<Project Sdk="Microsoft.NET.Sdk"><PropertyGroup><TargetFramework>net10.0</TargetFramework>${properties.join('')}</PropertyGroup><ItemGroup>${references.map((reference) => `<ProjectReference Include="${reference}" />`).join('')}${items.join('')}</ItemGroup></Project>\n`,
    )
    .extend('analyzer', ({ workspace }) => {
        const files = '.stub/dotnet';
        const folder = join(workspace.root, files);
        const report = posix.join(files, 'report.json');
        const print = (file: string) => `IFS= read -r line < "${file}"; printf '%s\\n' "$line"`;
        const command = (body = print(join(workspace.root, report))) =>
            workspace.commands(
                {
                    dotnet: `case "$*" in
  --version) ${print(join(folder, 'version'))}; exit ;;
esac
${body}`,
                },
                { folder },
            );
        workspace.write({ [posix.join(files, 'version')]: '10.0.100' });
        command();
        return { folder, report, command };
    })
    .extend('report', ({ analyzer }) => (projects: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown> & { readonly evaluated?: Record.ReadonlyRecord<string, unknown> }>) => ({
        ...Struct.Record(Record.keys(projects), '<Project Sdk="Microsoft.NET.Sdk" />\n'),
        [analyzer.report]: Formatter.formatJson({
            nodes: Record.toEntries(projects).map(([file, { evaluated, ...node }]) => ({
                file,
                name: parse(file).name,
                projectType: 'library',
                language: 'C#',
                platform: 'AnyCPU',
                targetExt: '.dll',
                evaluated: { configuration: 'Debug', outputs: [], documents: [], packed: '', platforms: [], ...evaluated },
                artifacts: '.artifacts/dotnet',
                ...Struct.Record(['test', 'packable', 'publishable', 'portable'], false),
                ...Struct.Record(['testHost', 'benchHost', 'version', 'releases'], null),
                ...Struct.Record(['testResults', 'artifactsName'], ''),
                assets: posix.join(posix.dirname(file), 'obj/project.assets.json'),
                ...Struct.Record(
                    [
                        'benchmarks',
                        'declared',
                        'references',
                        'inputs',
                        'imports',
                        'testInputs',
                        'supplied',
                        'assemblies',
                        'bases',
                        'packages',
                        'locks',
                        'restored',
                        'platforms',
                        'implicit',
                        'nativeAssets',
                        'nativeContent',
                        'nativeRuntimes',
                        'boundLibraries',
                        'testPackages',
                        'environment',
                        'runtime',
                        'externalPaths',
                        'checks',
                        'workloads',
                    ],
                    [],
                ),
                lookups: Struct.Record(['missing', 'present', 'variables'], []),
                ...node,
            })),
            solutions: {},
            failures: [],
        }),
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
