import { polyfills } from '#/dist/polyfills';
import { scriptRuntime } from '#/dist/script-runtime';
import { ScriptCompiler } from '#/script-compiler';
import type { ScriptRuntime } from '#/script-runtime.es5';

// --- [TYPES] ---------------------------------------------------------------------------

class ExtendScript extends ScriptCompiler {
    constructor({ runBody = (_, body) => body() }: { readonly runBody?: (<A>(globals: never, body: () => A, runtime: typeof ScriptRuntime) => A) | undefined } = {}) {
        super({
            targets: { ie: '6' },
            lineOffset: 1,
            program: (body) => `var body = ${body};\nvar runBody = ${String(runBody)};`,
            wrap: (lowered) =>
                ['(function (self) {', lowered, "if (typeof Object.keys !== 'function') {", polyfills, '}', scriptRuntime, 'return encodeURIComponent(runtime.ScriptRuntime.reply(function () { return runBody(self, function () { return { result: body.call(self) }; }, runtime.ScriptRuntime); }));', '})(this)'].join('\n'),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScript };
