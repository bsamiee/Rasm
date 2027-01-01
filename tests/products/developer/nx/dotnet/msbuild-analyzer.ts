import { readFileSync } from 'node:fs';
import { basename, join, posix } from 'node:path';
import { fileURLToPath } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import { msbuildReport } from '@rasm/testing-nx/msbuild-report';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Effect, Option, Record, Result, Stream, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [FIXTURES] ------------------------------------------------------------------------

const BUILD_PROPS = join(workspaceRoot, 'Directory.Build.props');

const test = Workspace.it
    .extend('frameworks', { scope: 'file' }, () => {
        const root = Result.getOrThrow(Xml.parse(readFileSync(BUILD_PROPS)));
        const group = Option.getOrThrow(Array.findFirst(Xml.children(root, 'PropertyGroup'), (entry) => Option.isSome(Xml.child(entry, 'SharedTargetFrameworks'))));
        return { [basename(BUILD_PROPS)]: Effect.runSync(Stream.fromIterable(Xml.toEvents({ ...root, children: [group] })).pipe(Stream.pipeThroughChannel(Xml.encodeString()), Stream.mkString)) };
    })
    .extend('msbuildAnalyzer', { scope: 'file' }, () => fileURLToPath(new URL('msbuild/dist/MsbuildAnalyzer.dll', import.meta.resolve('@rasm/nx-dotnet/package.json'))))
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
        const command = (body = print(join(workspace.root, report))) => workspace.commands({ dotnet: `case "$*" in --version) ${print(join(folder, 'version'))}; exit ;; esac\n${body}` }, { folder });
        workspace.write({ [posix.join(files, 'version')]: '10.0.100' });
        command();
        return { folder, report, command };
    })
    .extend('report', ({ analyzer }) => (projects: Parameters<typeof msbuildReport>[0]) => ({ ...Struct.Record(Record.keys(projects), '<Project Sdk="Microsoft.NET.Sdk" />\n'), [analyzer.report]: msbuildReport(projects) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { test };
