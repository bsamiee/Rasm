import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { host } from '@rasm/extendscript/host-script';
import { ScriptEngine } from '@rasm/extendscript/script-engine';
import { dialogs } from '#/dist/dialogs';

// --- [VALUES] --------------------------------------------------------------------------

const GLOBALS = ['app', 'event', 'security', 'spell', 'util', 'Report'] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const AcrobatProduct = {
    code: 'APRO',
    script: {
        engine: new ScriptEngine({
            targets: { firefox: '24' },
            offset: 0,
            program: (body) => `var body = function () { return (function (${GLOBALS.join(', ')}) { return ${body}; })(${GLOBALS.map((name) => `membrane.root.${name}`).join(', ')}).call(membrane.wrap(this)); };`,
            wrap: (lowered) => ['(function (self) {', lowered, dialogs, 'var membrane = dialogs.suppressDialogs(function () { return this; }());', host, 'return encodeURIComponent(host.ExtendScriptHost.reply(function () { return { result: body.call(self) }; }, { replace: membrane.unwrap }));', '})(this)'].join('\n'),
        }),
        suite: 'CARO',
    },
} as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { AcrobatProduct };
