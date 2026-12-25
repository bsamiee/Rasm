import { fileURLToPath } from 'node:url';
import { Codegen, Effect, Record, String } from 'effect';
import { bundleScript } from '#/bundle-script';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleScripts = Effect.fnUntraced(function* () {
    const scripts = yield* Effect.all({ scriptRuntime: bundleScript([fileURLToPath(import.meta.resolve('#/script-runtime.es5'))], 'runtime'), polyfills: bundleScript([fileURLToPath(import.meta.resolve('es5-shim')), fileURLToPath(import.meta.resolve('es5-shim/es5-sham.js'))]) }, { concurrency: 'unbounded' });
    return Record.fromEntries(
        Record.toEntries(scripts).flatMap(([name, script]) => [
            [`${String.kebabCase(name)}.js`, `const ${name} = ${Codegen.literal(script)};\n\nexport { ${name} };\n`],
            [`${String.kebabCase(name)}.d.ts`, `declare const ${name}: string;\n\nexport { ${name} };\n`],
        ]),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { sources: { runtime: { file: 'script-runtime.es5.ts' }, encoding: { project: '@rasm/object-model' } }, make: bundleScripts } };
