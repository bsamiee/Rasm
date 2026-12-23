import { execFileSync } from 'node:child_process';
import { join, parse, posix } from 'node:path';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Record, Struct } from 'effect';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const test = Workspace.it
    .extend('serverless', { auto: true }, ({}) => {
        vi.stubEnv('UseSharedCompilation', 'false');
    })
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
        const dotnet = execFileSync(...workspace.spawned('sh', ['-c', 'command -v dotnet'], { encoding: 'utf-8' })).trim();
        const print = (file: string) => `IFS= read -r line < "${file}"; printf '%s\\n' "$line"`;
        const command = (body = print(join(workspace.root, report))) =>
            workspace.commands(
                {
                    dotnet: `case "$*" in
  --version) ${print(join(folder, 'version'))}; exit ;;
  *MsbuildAnalyzer.csproj*) exec "${dotnet}" "$@" ;;
esac
${body}`,
                },
                { folder },
            );
        workspace.write({ [posix.join(files, 'version')]: '10.0.100' });
        command();
        return { folder, report, command };
    })
    .extend('report', ({ analyzer }) => (stated: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown> & { readonly evaluated?: Record.ReadonlyRecord<string, unknown> }>) => ({
        ...Struct.Record(Record.keys(stated), '<Project Sdk="Microsoft.NET.Sdk" />\n'),
        [analyzer.report]: Formatter.formatJson({
            nodes: Record.toEntries(stated).map(([file, { evaluated, ...node }]) => ({
                file,
                name: parse(file).name,
                projectType: 'library',
                language: 'C#',
                platform: 'AnyCPU',
                targetExt: '.dll',
                evaluated: { configuration: 'Debug', outputs: [], published: [], documents: [], packed: '', ...evaluated },
                artifacts: '.artifacts/dotnet',
                ...Struct.Record(['test', 'packable', 'publishable'], false),
                ...Struct.Record(['testHost', 'benchHost', 'version', 'releases'], null),
                ...Struct.Record(['testResults', 'artifactsName'], ''),
                ...Struct.Record(['frameworks', 'benchmarks', 'declared', 'references', 'inputs', 'imports', 'testInputs', 'supplied', 'assemblies', 'bases', 'packages', 'locks', 'restored', 'platforms', 'implicit', 'nativeAssets', 'nativeRuntimes', 'testPackages', 'environment', 'runtime', 'checks'], []),
                ...node,
            })),
            solutions: {},
            failures: [],
            probed: [],
            variables: [],
        }),
    }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
