import { type ConformanceRule, ReadOnlyConformanceTree, WritableConformanceTree } from '@nx/conformance';
import { DependencyType, type ProjectGraph, type ProjectGraphProjectNode } from '@nx/devkit';
import { fileDataDepTarget } from '@nx/devkit/internal';
import type { Workspace } from '@rasm/testing-nx/workspace';
import { Formatter, Predicate, Record, Struct } from 'effect';
import { createFileMap } from 'nx/src/project-graph/file-map-utils';

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        ...(fileMap.projectFileMap[source] ?? []).flatMap(({ deps = [] }) => deps.map((dep) => ({ source, target: fileDataDepTarget(dep), type: DependencyType.static }))),
        ...implicitDependencies.map((target) => ({ source, target, type: DependencyType.implicit })),
    ]);
    const tree = new ReadOnlyConformanceTree(workspace.root, false);
    const { details } = await rule.implementation({ tree, projectGraph: { nodes, dependencies, externalNodes }, fileMapCache: { version: '', nxVersion: '', pathMappings: {}, nxJsonPlugins: [], fileMap }, ruleOptions });
    const writable = new WritableConformanceTree(workspace.root, false);
    await rule.fixGenerator?.(writable, { violations: details.violations, ruleOptions });
    workspace.write(Record.fromEntries(writable.listChanges().map(({ path, content }) => [path, content] as const)));
    return details.violations.map((violation) => Struct.omit(violation, ['fixGeneratorData']));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { runRule };
