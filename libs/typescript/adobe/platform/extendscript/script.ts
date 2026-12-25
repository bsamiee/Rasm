import { host } from '#/dist/host';
import { polyfills } from '#/dist/polyfills';
import type { ExtendScriptHost } from '#/host.es5';
import { ScriptEngine } from '#/script-engine';

// --- [TYPES] ---------------------------------------------------------------------------

class ExtendScript extends ScriptEngine {
    constructor({ around = (_, body) => body() }: { readonly around?: (<A>(globals: never, body: () => A, host: typeof ExtendScriptHost) => A) | undefined } = {}) {
        super({
            targets: { ie: '6' },
            offset: 1,
            program: (body) => `var body = ${body};\nvar around = ${String(around)};`,
            wrap: (lowered) =>
                ['(function (self) {', lowered, "if (typeof Object.keys !== 'function') {", polyfills, '}', host, 'return encodeURIComponent(host.ExtendScriptHost.reply(function () { return around(self, function () { return { result: body.call(self) }; }, host.ExtendScriptHost); }));', '})(this)'].join('\n'),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScript };
