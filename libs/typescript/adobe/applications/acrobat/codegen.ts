import { fileURLToPath } from 'node:url';
import { bundleScript } from '@rasm/extendscript/bundle-script';
import { Codegen, Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleSuppressDialogs = Effect.fnUntraced(function* (): Effect.fn.Return<Readonly<Record<'suppress-dialogs.js' | 'suppress-dialogs.d.ts', string>>, Error> {
    const script = yield* Effect.orDie(bundleScript([fileURLToPath(import.meta.resolve('#/suppress-dialogs.es5'))], 'suppression'));
    return { 'suppress-dialogs.js': `const suppressDialogsScript = ${Codegen.literal(script)};\n\nexport { suppressDialogsScript };\n`, 'suppress-dialogs.d.ts': 'declare const suppressDialogsScript: string;\n\nexport { suppressDialogsScript };\n' };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { sources: { suppressDialogs: { file: 'suppress-dialogs.es5.ts' } }, make: bundleSuppressDialogs } };
