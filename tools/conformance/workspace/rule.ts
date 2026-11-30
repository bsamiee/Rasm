import { createConformanceRule } from '@nx/conformance';
import { readNxJson } from '@nx/devkit';
import { readNxMigrateConfig } from '@nx/devkit/internal';
import { Ajv } from 'ajv';
import { Array, Effect, Formatter, pipe, Record } from 'effect';
import nx from 'nx/package.json' with { type: 'json' };
import settings from 'nx/schemas/nx-schema.json' with { type: 'json' };
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALIGNED = new Set([nx.name, ...(readNxMigrateConfig({ 'nx-migrations': nx['nx-migrations'] }).packageGroup ?? []).filter(({ version }) => version === '*').map(({ package: name }) => name)]);

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'workspace',
    category: 'reliability',
    description: "Holds nx.json under Nx's settings schema, installs nx and every package of its migration group at one version, and gives release configuration to exactly the projects nx release resolves into its release groups, reporting each error nx release raises over nx.json release",
    implementation: ({ tree, projectGraph, fileMapCache }) =>
        Effect.gen(function* () {
            const validator = new Ajv({ strict: false, allErrors: true });
            const valid = validator.compile(settings);
            const nxJson = readNxJson(tree) ?? {};
            const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, fileMapCache.fileMap.projectFileMap, nxJson.release));
            const selected = new Set(Object.values(nxReleaseConfig?.groups ?? {}).flatMap(({ projects }) => projects));
            const installed = pipe(
                Object.values(projectGraph.externalNodes ?? {}),
                Array.filter(({ type, data }) => type === 'npm' && ALIGNED.has(data.packageName)),
                Array.groupBy(({ data }) => data.version),
                Record.collect((version, held) => `${version} (${Array.dedupe(held.map(({ data }) => data.packageName)).join(', ')})`),
            );
            const violations = [
                ...(valid(nxJson) ? [] : [{ file: 'nx.json', message: `nx.json ${validator.errorsText(valid.errors)}` }]),
                ...(installed.length > 1 ? [{ workspaceViolation: true, message: `Installs nx and its migration group at ${installed.join('; ')}, move each to one version in the catalog and lock` }] : []),
                ...(error === null
                    ? Object.values(projectGraph.nodes)
                          .filter(({ name, data }) => selected.has(name) !== (data.release !== undefined))
                          .map(({ name, data }) => ({ sourceProject: name, message: data.release === undefined ? `${name} is a release project without release configuration, give it both or neither` : `${name} holds release configuration outside nx.json release projects, give it both or neither` }))
                    : [{ file: 'nx.json', message: `nx.json release ${error.code} ${Formatter.format(error.data)}, which stops every nx release command, fix that release configuration` }]),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.runPromise),
});
