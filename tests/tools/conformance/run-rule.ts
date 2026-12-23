import { type ConformanceRule, ReadOnlyConformanceTree } from '@nx/conformance';
import { DependencyType, type ProjectGraph, type ProjectGraphProjectNode } from '@nx/devkit';
import { fileDataDepTarget } from '@nx/devkit/internal';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Formatter, Predicate, Record, Struct } from 'effect';
import { createFileMap } from 'nx/src/project-graph/file-map-utils';

// --- [OPERATIONS] ----------------------------------------------------------------------

const runRule = async <Options>(
    workspace: Workspace,
    rule: ConformanceRule<Options>,
    ruleOptions: Options,
    {
        projects = {},
        files = {},
        imports = {},
        externalNodes = {},
    }: { readonly projects?: Record.ReadonlyRecord<string, Partial<ProjectGraphProjectNode['data']>>; readonly files?: Record.ReadonlyRecord<string, unknown>; readonly imports?: Record.ReadonlyRecord<string, readonly string[]>; readonly externalNodes?: NonNullable<ProjectGraph['externalNodes']> },
) => {
    workspace.write(Record.map(files, (content) => (Predicate.isString(content) ? content : Formatter.formatJson(content))));
    const nodes = Record.map(projects, (data, name): ProjectGraphProjectNode => ({ name, type: data.projectType === 'application' ? 'app' : 'lib', data: { root: `libs/${name}`, ...data, name } }));
    const { fileMap } = createFileMap(
        { version: 2, projects: Record.map(nodes, Struct.get('data')) },
        Record.keys({ ...files, ...imports }).map((file) => ({ file, hash: file, deps: [...(imports[file] ?? [])] })),
    );
    const dependencies = Record.map(nodes, ({ data: { implicitDependencies = [] } }, source) => [
        ...Array.dedupe((fileMap.projectFileMap[source] ?? []).flatMap(({ deps = [] }) => deps.map(fileDataDepTarget))).map((target) => ({ source, target, type: DependencyType.static })),
        ...implicitDependencies.map((target) => ({ source, target, type: DependencyType.implicit })),
    ]);
    const { details } = await rule.implementation({ tree: new ReadOnlyConformanceTree(workspace.root, false), projectGraph: { nodes, dependencies, externalNodes }, fileMapCache: { version: '', nxVersion: '', pathMappings: {}, nxJsonPlugins: [], fileMap }, ruleOptions });
    return details.violations;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runRule };
