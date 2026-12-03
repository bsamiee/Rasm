import { Array, Cause, Effect, pipe } from 'effect';
import { build, type Plugin, type Rolldown } from 'vite';
import { checks } from '#/checks';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INJECTION = { query: /\?injection$/u, global: 'injected' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundled = Effect.fnUntraced(function* (entry: string, target: string | string[] | false) {
    const built = yield* Effect.tryPromise({
        try: () =>
            build({
                configFile: false,
                logLevel: 'warn',
                plugins: [checks()],
                build: { write: false, target, minify: true, sourcemap: false, assetsInlineLimit: () => true, lib: { entry, formats: ['iife'], name: INJECTION.global }, rolldownOptions: { output: { codeSplitting: false, exports: 'named' } } },
            }),
        catch: (cause) => new Cause.UnknownError(cause, `${entry} does not bundle into an injection`),
    });
    return yield* pipe(
        Array.ensure(built).flatMap((output) => ('output' in output ? output.output : [])),
        Array.findFirst((chunk): chunk is Rolldown.OutputChunk => chunk.type === 'chunk' && chunk.isEntry),
        Effect.fromOption(() => new Cause.NoSuchElementError(`${entry} bundles into no entry chunk`)),
    );
});

const wrapped = ({ code, exports }: Rolldown.OutputChunk): string => exports.map((name) => `export const ${name} = function (...args) { ${code}; return ${INJECTION.global}.${name}(...args); };`).join('\n');

// --- [COMPOSITION] ---------------------------------------------------------------------

const injection = (): Plugin => ({
    name: '@rasm/vite/injection',
    load: {
        filter: { id: INJECTION.query },
        handler(id) {
            return bundled(id.replace(INJECTION.query, ''), this.environment.config.build.target).pipe(
                Effect.tap((chunk) => Effect.sync(() => chunk.moduleIds.forEach((module) => this.addWatchFile(module)))),
                Effect.map((chunk) => ({ code: wrapped(chunk), moduleType: 'js' as const })),
                Effect.runPromise,
            );
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { injection };
