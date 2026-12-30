import { join, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { msbuildReport } from '@rasm/testing-nx/msbuild-report';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Record, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const MSBUILD_ANALYZER = join(fileURLToPath(import.meta.resolve('@rasm/nx-dotnet/package.json')), '../msbuild/dist/MsbuildAnalyzer.dll');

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
    .extend('report', ({ analyzer }) => (projects: Parameters<typeof msbuildReport>[0]) => ({ ...Struct.Record(Record.keys(projects), '<Project Sdk="Microsoft.NET.Sdk" />\n'), [analyzer.report]: msbuildReport(projects) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { MSBUILD_ANALYZER, test };
