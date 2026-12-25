import { fileURLToPath } from 'node:url';
import { Codegen, Effect, Record } from 'effect';
import { bundleScript } from '#/bundle-script';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundles = Effect.fnUntraced(function* () {
    const scripts = yield* Effect.all({ host: bundleScript([fileURLToPath(import.meta.resolve('#/host.es5'))], 'host'), polyfills: bundleScript([fileURLToPath(import.meta.resolve('es5-shim')), fileURLToPath(import.meta.resolve('es5-shim/es5-sham.js'))]) }, { concurrency: 'unbounded' });
    return Record.fromEntries(
        Record.toEntries(scripts).flatMap(([name, script]) => [
            [`${name}.js`, `const ${name} = ${Codegen.literal(script)};\n\nexport { ${name} };\n`],
            [`${name}.d.ts`, `declare const ${name}: string;\n\nexport { ${name} };\n`],
        ]),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { sources: { host: { file: 'host.es5.ts' }, encoding: { project: '@rasm/object-model' } }, make: bundles } };
