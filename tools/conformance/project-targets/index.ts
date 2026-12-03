import { relative } from 'node:path';
import { cwd } from 'node:process';
import { createConformanceRule, type ConformanceViolation } from '@nx/conformance';
import { type ProjectsConfigurations, type ProjectGraph, readProjectsConfigurationFromProjectGraph, type TargetConfiguration, type TargetDependencyConfig } from '@nx/devkit';
import { createTaskId, expandDependencyConfigSyntaxSugar, getExecutorInformation, normalizeDependencyConfigDefinition, parseExecutor } from '@nx/devkit/internal';
import { Ajv } from 'ajv';
import { Array, Formatter, Predicate, Record, Result, Struct } from 'effect';
import projectSchema from 'nx/schemas/project-schema.json' with { type: 'json' };
import { isGlobPattern } from 'nx/src/utils/globs';
import { combineOptionsForExecutor } from 'nx/src/utils/params';

// --- [TYPES] ---------------------------------------------------------------------------

interface ProjectTarget {
    readonly sourceProject: string;
    readonly target: string;
    readonly configuration: TargetConfiguration;
}

// --- [MODELS] --------------------------------------------------------------------------

const validator = new Ajv({ strict: false, allErrors: true });
const validateProject = validator.compile(projectSchema);
const targetSchema = projectSchema.properties.targets.additionalProperties;
const validateOptions = validator.compile({ type: targetSchema.type, properties: Struct.pick(targetSchema.properties, ['executor', 'options']) });
const validateConfiguration = validator.compile(targetSchema.properties.configurations.additionalProperties);
const validateDependency = validator.compile(targetSchema.properties.dependsOn.items);

// --- [OPERATIONS] ----------------------------------------------------------------------

const errorText = (cause: unknown): string => (Error.isError(cause) ? cause.message : Formatter.format(cause));

const resolves = (entry: string | TargetDependencyConfig, name: string, graph: ProjectGraph, targetNames: string[]): boolean => {
    const selector = expandDependencyConfigSyntaxSugar(entry, graph, name);
    const workspaceGlob = selector.projects === undefined && isGlobPattern(selector.target);
    return normalizeDependencyConfigDefinition(selector, name, graph, targetNames).some(({ target, projects, dependencies }) => workspaceGlob || dependencies === true || projects.some((project) => Object.hasOwn(graph.nodes[project]?.data.targets ?? {}, target)));
};

const invalidOptions = ({ sourceProject, target, configuration }: ProjectTarget, { root, directory, projects }: { readonly root: string; readonly directory: string; readonly projects: ProjectsConfigurations['projects'] }): ConformanceViolation[] => {
    if (!validateOptions(configuration)) {
        return [];
    }
    const { configurations, defaultConfiguration, executor } = configuration;
    const defaultName = Predicate.isString(defaultConfiguration) ? defaultConfiguration : '';
    const variants = Predicate.isReadonlyObject(configurations) ? configurations : {};
    const options = { ...Struct.pick(configuration, ['options']), configurations: Record.filter(variants, (value) => validateConfiguration(value)) };
    const checked = [...(Object.hasOwn(variants, defaultName) ? [] : [defaultName]), ...Record.keys(options.configurations)];
    return Array.filterMap(checked, (named) =>
        Result.try((): unknown => {
            const { schema } = getExecutorInformation(...parseExecutor(executor ?? 'nx:run-commands'), root, projects);
            return combineOptionsForExecutor({}, named, options, schema, sourceProject, directory);
        }).pipe(
            Result.flip,
            Result.map((cause) => ({ sourceProject, message: `${createTaskId(sourceProject, target, named)} ${errorText(cause)}` })),
        ),
    );
};

const invalidDependencies = ({ sourceProject, target, configuration: { dependsOn } }: ProjectTarget, graph: ProjectGraph, targetNames: string[]): ConformanceViolation[] =>
    Array.filterMap(Array.isArray(dependsOn) ? dependsOn.filter((entry) => validateDependency(entry)) : [], (entry) =>
        Result.try({ try: () => resolves(entry, sourceProject, graph, targetNames), catch: errorText }).pipe(
            Result.filterOrFail(Boolean, () => 'names no target, name an existing target or drop the entry'),
            Result.flip,
            Result.map((reason) => ({ sourceProject, message: `${createTaskId(sourceProject, target, undefined)} dependsOn ${JSON.stringify(entry)} ${reason}` })),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'project-targets',
    category: 'consistency',
    description: 'Checks the merged project schema, executor options for every configuration, and dependency selectors that match no target.',
    implementation: ({ tree, projectGraph }) => {
        const { projects } = readProjectsConfigurationFromProjectGraph(projectGraph);
        const workspace = { root: tree.root, directory: relative(tree.root, cwd()), projects };
        const nodes = Object.values(projectGraph.nodes);
        const targets = nodes.flatMap(({ name: sourceProject, data }) => (Predicate.isReadonlyObject(data.targets) ? Record.collect(Record.filter(data.targets, Predicate.isReadonlyObject), (target, configuration) => ({ sourceProject, target, configuration })) : []));
        const targetNames = Array.dedupe(targets.map(Struct.get('target')));
        const violations = [
            ...nodes.flatMap(({ name, data }) => (validateProject(data) ? [] : [{ sourceProject: name, message: `${name} ${validator.errorsText(validateProject.errors)}` }])),
            ...targets.flatMap((target) => [...invalidOptions(target, workspace), ...invalidDependencies(target, projectGraph, targetNames)]),
        ];
        return Promise.resolve({ severity: 'high', details: { violations } });
    },
});
