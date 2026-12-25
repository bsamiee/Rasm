import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { ScriptCompiler } from '@rasm/extendscript/script-compiler';
import { scriptRuntime } from '@rasm/extendscript/script-runtime';
import { suppressDialogsScript } from '#/dist/suppress-dialogs';
import { suppressDialogs } from '#/suppress-dialogs.es5';

// --- [VALUES] --------------------------------------------------------------------------

const { names } = suppressDialogs({});

// --- [COMPOSITION] ---------------------------------------------------------------------

const AcrobatProduct = {
    code: 'com.adobe.Acrobat.Pro',
    script: {
        compiler: new ScriptCompiler({
            targets: { firefox: '24' },
            program: (body) => `var program = function (${names.join(', ')}) { return ${body}; };`,
            wrap: (lowered) =>
                [
                    '(function (self) { var origin = new Error();',
                    lowered,
                    suppressDialogsScript,
                    scriptRuntime,
                    'var membrane = suppression.suppressDialogs(function () { return this; }(), origin);',
                    'return encodeURIComponent(runtime.ScriptRuntime.reply(function () { return { result: membrane.run(program, self) }; }, { replace: membrane.unwrap }));',
                    '})(this)',
                ].join('\n'),
        }),
        suite: 'CARO',
    },
} as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AcrobatProduct };
