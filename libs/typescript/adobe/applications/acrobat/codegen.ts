import { fileURLToPath } from 'node:url';
import { bundleScript } from '@rasm/extendscript/bundle-script';
import { Codegen, Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundle = Effect.fnUntraced(function* (): Effect.fn.Return<Readonly<Record<'dialogs.js' | 'dialogs.d.ts', string>>, Error> {
    const dialogs = yield* Effect.orDie(bundleScript([fileURLToPath(import.meta.resolve('#/suppress-dialogs.es5'))], 'dialogs'));
    return { 'dialogs.js': `const dialogs = ${Codegen.literal(dialogs)};\n\nexport { dialogs };\n`, 'dialogs.d.ts': 'declare const dialogs: string;\n\nexport { dialogs };\n' };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { sources: { dialogs: { file: 'suppress-dialogs.es5.ts' } }, make: bundle } };
