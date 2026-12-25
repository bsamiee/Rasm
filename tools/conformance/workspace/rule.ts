import { layer } from '@effect/platform-node/NodeServices';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { joinPathFragments, type NxJsonConfiguration, readJson, readNxJson } from '@nx/devkit';
import { type PackageJson, readNxMigrateConfig } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Ajv, type SchemaObject } from 'ajv';
import { Array, Effect, Formatter, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import nxManifest from 'nx/package.json' with { type: 'json' };
import nxSchema from 'nx/schemas/nx-schema.json' with { type: 'json' };
import projectSchema from 'nx/schemas/project-schema.json' with { type: 'json' };
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';

// --- [VALUES] --------------------------------------------------------------------------

const ALIGNED_PACKAGES = new Set([nxManifest.name, ...(readNxMigrateConfig(Struct.pick(nxManifest, ['name', 'version', 'nx-migrations'])).packageGroup ?? []).filter(({ version }) => version === '*').map(({ package: name }) => name)]);

// --- [TYPES] ---------------------------------------------------------------------------

const Metadata = Schema.Struct({ platforms: Schema.NonEmptyArray(NxWorkspace.Platform).check(Schema.isUnique()).pipe(Schema.optionalKey), technologies: Schema.NonEmptyArray(Schema.NonEmptyString).check(Schema.isUnique()).pipe(Schema.optionalKey), host: Schema.optionalKey(Schema.NonEmptyString) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMetadata = Schema.decodeUnknownResult(Metadata, { errors: 'all' });
const refuseBySchema = (schema: SchemaObject, subject: string) => {
    const validate = new Ajv({ strict: false, allErrors: true, verbose: true }).compile(schema);
    return (value: unknown): Option.Option<string> => (validate(value) ? Option.none() : Option.some((validate.errors ?? []).map(({ instancePath, message, data }) => `${subject}${instancePath} ${message}${Predicate.isObjectOrArray(data) ? '' : `, found ${Formatter.formatJson(data)}`}`).join(', ')));
};
const refuseNxJson = refuseBySchema(nxSchema, 'nx.json');
const refuseProject = refuseBySchema(projectSchema, 'project');
const describeCause = (cause: unknown) => (Error.isError(cause) ? cause.message : Formatter.format(cause));

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'workspace',
    category: 'reliability',
    description: 'Validates nx.json and project schemas, Nx package group version alignment, project tags beyond those Nx infers or nx.json releases by, metadata hygiene, release project selection, git-tracked ignored files, and rows of the root .gitignore that name a path of one project.',
    implementation: ({ tree, projectGraph, fileMapCache }) =>
        Effect.gen(function* () {
            const nxJson = Result.try({ try: (): NxJsonConfiguration => readNxJson(tree) ?? {}, catch: describeCause });
            const { release } = Result.getOrElse(nxJson, (): NxJsonConfiguration => ({}));
            const selectors = new Set([release, ...Record.values(release?.groups ?? {})].flatMap((selection) => Array.ensure(selection?.projects ?? [])));
            const nodes = Record.values(projectGraph.nodes);
            const releaseProjects = nodes.filter(({ data }) => Record.values<string, unknown>(data.release ?? {}).some(Predicate.isNotUndefined));
            const releaseViolations =
                (release === undefined && releaseProjects.length === 0) || Option.isSome(refuseNxJson({ release }))
                    ? Effect.succeed(Array.empty<ConformanceViolation>())
                    : Effect.tryPromise({ try: () => createNxReleaseConfig(projectGraph, fileMapCache.fileMap.projectFileMap, release), catch: describeCause }).pipe(
                          Effect.match({
                              onFailure: (reason): ConformanceViolation[] => [{ file: 'nx.json', message: `does not resolve release configuration, ${reason}` }],
                              onSuccess: ({ error, nxReleaseConfig }) => {
                                  const selected = new Set(Record.values(nxReleaseConfig?.groups ?? {}).flatMap(({ projects }) => projects));
                                  return error === null
                                      ? releaseProjects.filter(({ name }) => !selected.has(name)).map(({ name }) => ({ sourceProject: name, message: 'holds release configuration outside nx.json release projects, select the project or drop it' }))
                                      : [{ file: 'nx.json', message: `release ${error.code} ${Formatter.format(error.data)}` }];
                              },
                          }),
                      );
            const trackedIgnoredFiles = tree.exists('.git')
                ? runProcess(['git', 'ls-files', '-i', '--exclude-standard', '-c', '-z', '--format=%(objecttype) %(path)'], { cwd: tree.root }).pipe(Effect.map(({ stdout }) => stdout.split('\0').flatMap((entry) => (entry.startsWith('blob ') ? [entry.slice('blob '.length)] : []))))
                : Effect.succeed(Array.empty<string>());
            const ignoreRows = tree.isFile('.gitignore') ? (tree.read('.gitignore', 'utf-8') ?? '').split(/\r?\n/v) : [];
            const versions = pipe(
                Record.values(projectGraph.externalNodes ?? {}),
                Array.filter(({ type, data }) => type === 'npm' && ALIGNED_PACKAGES.has(data.packageName)),
                Array.groupBy(({ data }) => data.version),
                Record.collect((version, packages) => `${version} (${Array.dedupe(packages.map(({ data }) => data.packageName)).join(', ')})`),
            );
            const violations: ConformanceViolation[] = [
                ...Result.match(nxJson, { onFailure: (reason) => [{ file: 'nx.json', message: `does not parse as Nx configuration, ${reason}` }], onSuccess: (config) => Option.toArray(refuseNxJson(config)).map((message) => ({ file: 'nx.json', message })) }),
                ...(versions.length > 1 ? [{ workspaceViolation: true, message: `Installs nx and its migration group at ${versions.join('; ')}, move each to one version` }] : []),
                ...nodes.flatMap(({ name, data: { root, tags = [] } }) => {
                    const file = joinPathFragments(root, 'package.json');
                    const { keywords = [], nx } = tree.isFile(file) ? readJson<PackageJson & { readonly keywords?: readonly string[] }>(tree, file) : {};
                    const inferred = new Set(['public', 'private', ...keywords].map((keyword) => `npm:${keyword}`));
                    return tags.filter((tag) => !selectors.has(`tag:${tag}`) && (nx?.tags?.includes(tag) === true || !inferred.has(tag))).map((tag) => ({ sourceProject: name, message: `carries unapproved tag ${tag}, state it as project metadata instead` }));
                }),
                ...nodes.flatMap(({ name, data }) => Option.toArray(refuseProject(data)).map((message) => ({ sourceProject: name, message }))),
                ...Array.filterMap(nodes, ({ name, data: { metadata = {} } }) => Result.flip(decodeMetadata(metadata)).pipe(Result.map(({ message }) => ({ sourceProject: name, message: `states invalid metadata, ${message}` })))),
                ...(yield* releaseViolations),
                ...(yield* trackedIgnoredFiles).map((file) => ({ file, message: 'is tracked by git while matched by .gitignore, untrack it or refine .gitignore so Nx hashes it consistently' })),
                ...nodes.flatMap(({ name, data: { root } }) => ignoreRows.filter((row) => row.replace(/^!?\//v, '').startsWith(`${root}/`)).map((row) => ({ sourceProject: name, message: `is named by row ${row} of the root .gitignore, which Nx hashes into every task, state the row in a .gitignore of the project` }))),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.provide(layer), Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
