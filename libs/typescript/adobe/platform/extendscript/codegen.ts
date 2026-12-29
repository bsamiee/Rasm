import { fileURLToPath } from 'node:url';
import { Codegen, Effect, Record, String } from 'effect';
import { bundleScript } from '#/bundle-script';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleScripts = Effect.fnUntraced(function* ({ runtime }: { readonly runtime: string }) {
    const scripts = yield* Effect.all({ scriptRuntime: bundleScript([runtime], 'runtime'), polyfills: bundleScript([fileURLToPath(import.meta.resolve('es5-shim')), fileURLToPath(import.meta.resolve('es5-shim/es5-sham.js'))]) }, { concurrency: 'unbounded' });
    return Record.fromEntries(
        Record.toEntries(scripts).flatMap(([name, script]) => {
            const file = String.kebabCase(name);
            const exports = `\n\nexport { ${name} };\n`;
            return [
                [`${file}.js`, `const ${name} = ${Codegen.literal(script)};${exports}`],
                [`${file}.d.ts`, `declare const ${name}: string;${exports}`],
            ];
        }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { sources: { runtime: { file: 'script-runtime.es5.ts' } }, make: bundleScripts } };
