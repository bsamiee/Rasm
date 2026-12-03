import { createConformanceRule } from '@nx/conformance';
import { readNxJson } from '@nx/devkit';
import { readNxMigrateConfig } from '@nx/devkit/internal';
import { Ajv } from 'ajv';
import { Array, Effect, Formatter, Option, Predicate, pipe, Record } from 'effect';
import nx from 'nx/package.json' with { type: 'json' };
import settings from 'nx/schemas/nx-schema.json' with { type: 'json' };
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALIGNED = new Set([nx.name, ...(readNxMigrateConfig({ 'nx-migrations': nx['nx-migrations'] }).packageGroup ?? []).filter(({ version }) => version === '*').map(({ package: name }) => name)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const validator = new Ajv({ strict: false, allErrors: true });
const validateSettings = validator.compile(settings);

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'workspace-configuration',
    category: 'reliability',
    description: 'Checks the Nx workspace schema, versions of packages in the Nx migration group, and effective release configuration.',
    implementation: ({ tree, projectGraph, fileMapCache }) =>
        Effect.gen(function* () {
            const nxJson = readNxJson(tree) ?? {};
            const errors = validateSettings(nxJson) ? [] : (validateSettings.errors ?? []);
            const overrides = Object.values(projectGraph.nodes).filter(({ data }) => Object.values(data.release ?? {}).some(Predicate.isNotUndefined));
            const checkRelease = (nxJson.release !== undefined || overrides.length > 0) && !errors.some(({ instancePath }) => instancePath.split('/', 2)[1] === 'release');
            const installed = pipe(
                Object.values(projectGraph.externalNodes ?? {}),
                Array.filter(({ type, data }) => type === 'npm' && ALIGNED.has(data.packageName)),
                Array.groupBy(({ data }) => data.version),
                Record.collect((version, held) => `${version} (${Array.dedupe(held.map(({ data }) => data.packageName)).join(', ')})`),
            );
            const release = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, fileMapCache.fileMap.projectFileMap, nxJson.release)).pipe(
                Effect.map(({ error, nxReleaseConfig }) => {
                    if (error !== null) {
                        return [{ file: 'nx.json', message: `nx.json release ${error.code} ${Formatter.format(error.data)}, which stops every nx release command, fix that release configuration` }];
                    }
                    const selected = new Set(Object.values(nxReleaseConfig?.groups ?? {}).flatMap(({ projects }) => projects));
                    return overrides.filter(({ name }) => !selected.has(name)).map(({ name }) => ({ sourceProject: name, message: `${name} holds release configuration outside nx.json release projects, which nx release never reads, select the project or drop that configuration` }));
                }),
                Effect.when(Effect.succeed(checkRelease)),
                Effect.map(Option.getOrElse(() => [])),
            );
            const violations = [
                ...(errors.length === 0 ? [] : [{ file: 'nx.json', message: `nx.json ${validator.errorsText(errors)}` }]),
                ...(installed.length > 1 ? [{ workspaceViolation: true, message: `Installs nx and its migration group at ${installed.join('; ')}, move each to one version in the catalog and lock` }] : []),
                ...release,
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.runPromise),
});
