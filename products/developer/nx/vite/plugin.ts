import { findPackageJSON } from 'node:module';
import { join, posix } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { getServerAddress, quoteShellArg } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { evaluate } from '@rasm/nx/worker';
import { Array, Effect, Glob, Option, Schema, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENV_PREFIX_RUNTIME = `node -p ${quoteShellArg('Object.entries(process.env).filter(([name]) => process.argv.slice(1).some((prefix) => name.startsWith(prefix))).sort().join()')} --`;

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    buildTargetName: Schema.optionalKey(Schema.NonEmptyString),
    serveTargetName: Schema.optionalKey(Schema.NonEmptyString),
    previewTargetName: Schema.optionalKey(Schema.NonEmptyString),
    cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
});

class ServerEndpoint extends Schema.Opaque<ServerEndpoint>()(
    Schema.Struct({
        port: Schema.Int,
        host: Schema.optionalKey(Schema.String),
    }),
) {}

const Reply = Schema.Struct({
    page: Schema.String,
    cache: Schema.String,
    library: Schema.Boolean,
    buildable: Schema.Boolean,
    signals: Schema.Boolean,
    served: Schema.Boolean,
    servers: Schema.Struct({
        serve: ServerEndpoint,
        preview: ServerEndpoint,
    }),
    singleExecutable: Schema.Boolean,
    written: Schema.Array(Schema.String),
    env: Schema.Struct({
        directory: Schema.optionalKey(Schema.String),
        files: Schema.Array(Schema.String),
        prefixes: Schema.Array(Schema.String),
    }),
});

// --- [SERVICES] ------------------------------------------------------------------------

const WORKER_URL = import.meta.resolve('#/worker');
const WORKER = fileURLToPath(WORKER_URL);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readyWhenFor = (signals: boolean, endpoint: ServerEndpoint): NonNullable<TargetConfiguration['readyWhen']> => {
    if (signals) {
        return { signal: true };
    }
    const address = getServerAddress(endpoint.port, endpoint.host);
    const port = `{options.port ?? ${address?.port ?? 0}}`;
    return address?.host === undefined ? { port } : { port, host: `{options.host ?? ${address.host}}` };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    worker: WORKER_URL,
    glob: '**/vite.config.{js,mjs,ts,cjs,mts,cts}',
    technology: 'vite',
    options: Options,
    nodes: Effect.fnUntraced(function* (file, options, { workspaceRoot, exec, targetName, isProject, isContained, ancestors, input, relativize, resolveOutput, unregistered }) {
        const root = posix.dirname(file);
        if (!isProject(root)) {
            return unregistered(root);
        }
        const outDir = UndefinedOr.map(options.outputPath, (template) => posix.relative(root, resolveOutput(template, root)) || '.');
        const resolved = yield* evaluate(WORKER, workspaceRoot, file, Reply, { ...(outDir !== undefined && { outDir }) });
        const { packages, installed } = evaluate.findPackages(workspaceRoot, file, ['vite'], resolved.loaded);
        const sourceInput = input(root);
        const configInput = yield* evaluate.configInputs({ workspaceRoot, root, input: sourceInput, loaded: resolved.loaded, packages });
        const contained = (at: string) => Option.liftPredicate(relativize(at), isContained);
        const folders = Array.dedupe(resolved.written.map(relativize));
        const outputs = folders.filter((to) => !folders.some((other) => other !== to && ancestors(to).includes(other)));
        const cache = Option.getOrUndefined(contained(resolved.cache));
        const envDir = Option.flatMap(Option.fromUndefinedOr(resolved.env.directory), contained);
        const buildName = targetName('build');
        const outDirArgs = outDir === undefined ? [] : ['--outDir', outDir];
        const sharedInputs: NonNullable<TargetConfiguration['inputs']> = [
            sourceInput,
            ...configInput.inputs,
            ...Option.toArray(envDir).map((at) => ({ fileset: posix.join('{workspaceRoot}', escapeGlob(at), '.env*'), includeIgnored: true })),
            ...(resolved.env.prefixes.length > 0 ? [{ runtime: `${ENV_PREFIX_RUNTIME} ${resolved.env.prefixes.map(quoteShellArg).join(' ')}` }] : []),
            { env: 'NODE_ENV' },
        ];
        const serverTarget = (command: 'serve' | 'preview', dependsOn: NonNullable<TargetConfiguration['dependsOn']>): TargetConfiguration => ({
            executor: 'nx:run-commands',
            options: { cwd: root, command: command === 'serve' ? ['vite', '--configLoader', 'native'] : ['vite', 'preview', '--configLoader', 'native', ...outDirArgs] },
            dependsOn,
            inputs: sharedInputs,
            continuous: true,
            readyWhen: readyWhenFor(resolved.signals, resolved.servers[command]),
            metadata: { help: { command: command === 'serve' ? `${exec} vite --help` : `${exec} vite preview --help`, example: { args: ['--port', '<port>'] } } },
        });
        const targets = resolved.buildable
            ? [
                  {
                      verb: 'build',
                      target: {
                          executor: 'nx:run-commands',
                          options: { cwd: root, command: ['vite', 'build', '--configLoader', 'native', ...outDirArgs, ...(outDir === undefined ? [] : ['--emptyOutDir'])] },
                          dependsOn: [...configInput.dependsOn, `^${buildName}`],
                          cache: true,
                          inputs: [...sharedInputs, ...(resolved.singleExecutable ? [{ runtime: 'node --version' }] : [])],
                          outputs: outputs.map((at) => posix.join('{workspaceRoot}', escapeGlob(at))),
                          metadata: { help: { command: `${exec} vite build --help`, example: { args: ['--mode', 'production'] } } },
                      } satisfies TargetConfiguration,
                  },
                  ...(resolved.served
                      ? [
                            { verb: 'serve', target: serverTarget('serve', [...configInput.dependsOn]) },
                            { verb: 'preview', target: serverTarget('preview', [...configInput.dependsOn, buildName]) },
                        ]
                      : []),
              ]
            : [];
        const ownerManifest = findPackageJSON(pathToFileURL(join(workspaceRoot, file)));
        const ownerRelative = Option.flatMap(Option.fromUndefinedOr(ownerManifest), contained);
        const workspaceSources = [...resolved.loaded, ...configInput.tsconfigs, ...Option.toArray(contained(resolved.page)), posix.join(root, 'package.json'), posix.join(root, 'project.json'), ...Option.toArray(ownerRelative)];
        const externalInstalled = [...installed, ...resolved.env.files, ...(ownerManifest !== undefined && Option.isNone(ownerRelative) ? [ownerManifest] : [])];
        return {
            projects: {
                [root]: {
                    ...(resolved.buildable && { projectType: resolved.library ? ('library' as const) : ('application' as const) }),
                    ...(targets.length > 0 && { targets }),
                    ...(cache !== undefined && {
                        clean: {
                            cachePatterns: [Glob.escape(cache)],
                            metadata: { description: `Under configuration cache, removes Vite cacheDir ${cache}` },
                        },
                    }),
                },
            },
            sources: Array.dedupe(workspaceSources).map(escapeGlob),
            installed: Array.dedupe(externalInstalled),
            environment: ['NODE_ENV', ...resolved.env.prefixes.map((prefix) => `${prefix}*`)],
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
