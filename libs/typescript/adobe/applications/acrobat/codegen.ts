import { bundleScript } from '@rasm/extendscript/bundle-script';
import { Codegen, Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleSuppressDialogs = Effect.fnUntraced(function* ({ suppressDialogs }: { readonly suppressDialogs: string }): Effect.fn.Return<Readonly<Record<'suppress-dialogs.js' | 'suppress-dialogs.d.ts', string>>, Error> {
    const script = yield* bundleScript([suppressDialogs], 'suppression');
    return { 'suppress-dialogs.js': `const suppressDialogsScript = ${Codegen.literal(script)};\n\nexport { suppressDialogsScript };\n`, 'suppress-dialogs.d.ts': 'declare const suppressDialogsScript: string;\n\nexport { suppressDialogsScript };\n' };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { dist: { sources: { suppressDialogs: { file: 'suppress-dialogs.es5.ts' } }, make: bundleSuppressDialogs } };
