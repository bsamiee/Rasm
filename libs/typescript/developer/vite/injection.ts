import { Array, Cause, Effect } from 'effect';
import { build, type Plugin, type ResolvedBuildEnvironmentOptions, type Rolldown } from 'vite';
import { checks } from '#/checks';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INJECTION = { query: /\?.*$/u, global: 'injected' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundled = (entry: string, target: ResolvedBuildEnvironmentOptions['target']) =>
    Effect.tryPromise({
        try: () =>
            build({
                configFile: false,
                logLevel: 'warn',
                plugins: [checks()],
                build: { write: false, target, minify: true, sourcemap: false, assetsInlineLimit: () => true, lib: { entry, formats: ['iife'], name: INJECTION.global }, rolldownOptions: { output: { codeSplitting: false, exports: 'named' } } },
            }),
        catch: (cause) => new Cause.UnknownError(cause, `${entry} does not bundle into an injection`),
    }).pipe(
        Effect.map((built) => Array.findFirst(Array.ensure(built), (output) => 'output' in output)),
        Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${entry} bundles into no entry chunk`))),
        Effect.filterOrFail(
            ({ output }) => output.length === 1,
            ({ output }) => new Cause.IllegalArgumentError(`${entry} bundles into ${output.map(({ fileName }) => fileName).join(', ')}, and an injection is one file`),
        ),
        Effect.map(({ output: [chunk] }) => chunk),
    );

const wrapped = ({ code, exports }: Rolldown.OutputChunk): string => exports.map((name) => `export const ${name} = function (...args) { ${code}; return ${INJECTION.global}.${name}(...args); };`).join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

const injection = (): Plugin => ({
    name: '@rasm/vite/injection',
    resolveId: {
        order: 'pre',
        filter: { id: /\?injection$/u },
        handler(source, importer) {
            return Effect.promise(() => this.resolve(source, importer, { skipSelf: true })).pipe(
                Effect.map((resolved) => resolved && `\0${resolved.id}`),
                Effect.runPromise,
            );
        },
    },
    load: {
        filter: { id: /^\0.*\?injection$/u },
        handler(id) {
            return bundled(id.slice(1).replace(INJECTION.query, ''), this.environment.config.build.target).pipe(
                Effect.tap((chunk) => Effect.sync(() => chunk.moduleIds.forEach((module) => this.addWatchFile(module.replace(INJECTION.query, ''))))),
                Effect.map((chunk) => ({ code: wrapped(chunk), moduleType: 'js' as const })),
                Effect.runPromise,
            );
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { injection };
