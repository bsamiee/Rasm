import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { ScriptCompiler } from '@rasm/extendscript/script-compiler';
import { scriptRuntime } from '@rasm/extendscript/script-runtime';
import { uxpDeclarations } from '@rasm/uxp/declarations.node';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Formatter } from 'effect';
import type { InDesignDOMObject } from 'indesign-uxp-types/flat';
import { INDESIGN_DECLARATIONS } from '#/declarations.node';
import { UndoStep } from '#/undo-step';

// --- [COMPOSITION] ---------------------------------------------------------------------

const InDesignProduct = {
    code: UxpManifest.hosts.ID.product,
    typescript: uxpDeclarations(INDESIGN_DECLARATIONS),
    script: {
        compiler: new ScriptCompiler({
            targets: UxpManifest.engine,
            lineOffset: 2,
            wrap: (body, label) =>
                [
                    `(() => { const { script } = require('uxp'); const answer = (reply) => script.setResult(encodeURIComponent(reply)); try {`,
                    `const undoStep = { preferences: ${String(UndoStep.preferences)}, run: ${String(UndoStep.run)} }; const indesign = require('indesign'); const previous = Error.prepareStackTrace; const lines = [];`,
                    scriptRuntime,
                    `Error.prepareStackTrace = (error, frames) => { lines.push(...frames.filter((frame) => frame.getScriptNameOrSourceURL() === 'body.js').map((frame) => frame.getLineNumber())); return String(error); };`,
                    `try { answer(runtime.ScriptRuntime.reply(() => runtime.ScriptRuntime.preserve(indesign.app.scriptPreferences, undoStep.preferences(indesign), () => undoStep.run(indesign, () => { let value; try { value = new Function(${Formatter.formatJson(`return ${body}\n//# sourceURL=body.js`)})()(); } catch (error) { void error?.stack; throw { message: String(error?.message ?? error), number: error?.number, line: lines[0] }; }`,
                    `if (typeof value?.then === 'function') { value.then(undefined, () => undefined); throw { _tag: 'IllegalArgument', message: 'body returned a promise: do script runs synchronously' }; } return { result: value }; }, ${Formatter.formatJson(label)})), { describe: ${String(
                        (value: object): { readonly type: string; readonly specifier: string; readonly valid: boolean; readonly name?: string } | undefined => {
                            try {
                                const object: Partial<Pick<InDesignDOMObject<unknown>, 'constructorName' | 'isValid' | 'toSpecifier'>> & { readonly name?: unknown } = value;
                                const specifier = typeof object.toSpecifier === 'function' ? object.toSpecifier() : undefined;
                                return specifier === undefined || object.constructorName === undefined || object.isValid === undefined ? undefined : { type: object.constructorName, specifier, valid: object.isValid, ...(object.isValid && typeof object.name === 'string' && { name: object.name }) };
                            } catch {
                                return undefined;
                            }
                        },
                    )} }));`,
                    `} finally { Error.prepareStackTrace = previous; } } catch (error) { answer(JSON.stringify({ _tag: 'Thrown', message: String(error?.message ?? error), number: error?.number })); } })();`,
                ].join('\n'),
        }),
        language: 'USLg',
    },
} as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignProduct };
