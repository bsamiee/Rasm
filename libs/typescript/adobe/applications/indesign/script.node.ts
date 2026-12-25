import { UxpManifest } from '@rasm/uxp/manifest';
import { Formatter, Function } from 'effect';
import type { InDesignDOMObject } from 'indesign-uxp-types/flat';
import { runInUndoStep } from '#/undo-step';

// --- [OPERATIONS] ----------------------------------------------------------------------

const InDesignScript = {
    language: 'USLg',
    envelope: ({ host }: { readonly host: string }) => ({
        targets: UxpManifest.engine,
        offset: 2,
        program: Function.identity<string>,
        wrap: (body: string, label: string) =>
            [
                `(() => { const { script } = require('uxp'); const answer = (reply) => script.setResult(encodeURIComponent(reply)); try {`,
                `const around = ${String(runInUndoStep)}; const hosted = require('indesign'); const prepare = Error.prepareStackTrace; const lines = [];`,
                host,
                `Error.prepareStackTrace = (error, frames) => { lines.push(...frames.filter((frame) => frame.getScriptNameOrSourceURL() === 'body.js').map((frame) => frame.getLineNumber())); return String(error); };`,
                `try { answer(host.ExtendScriptHost.reply(() => around(hosted, () => { let value; try { value = new Function(${Formatter.formatJson(`return ${body}\n//# sourceURL=body.js`)})()(); } catch (error) { void error?.stack; throw { message: String(error?.message ?? error), number: error?.number, line: lines[0] }; }`,
                `if (typeof value?.then === 'function') { value.then(undefined, () => undefined); throw { _tag: 'IllegalArgument', message: 'body returned a promise: do script runs synchronously' }; } return { result: value }; }, ${Formatter.formatJson(label)}), { describe: ${String(
                    (value: object): { readonly type: string; readonly specifier: string; readonly valid: boolean; readonly name?: string } | undefined => {
                        try {
                            const held: Partial<Pick<InDesignDOMObject<unknown>, 'constructorName' | 'isValid' | 'toSpecifier'>> & { readonly name?: unknown } = value;
                            const specifier = typeof held.toSpecifier === 'function' ? held.toSpecifier() : undefined;
                            return specifier === undefined || held.constructorName === undefined || held.isValid === undefined ? undefined : { type: held.constructorName, specifier, valid: held.isValid, ...(held.isValid && typeof held.name === 'string' && { name: held.name }) };
                        } catch {
                            return undefined;
                        }
                    },
                )} }));`,
                `} finally { Error.prepareStackTrace = prepare; } } catch (error) { answer(JSON.stringify({ _tag: 'Thrown', message: String(error?.message ?? error), number: error?.number })); } })();`,
            ].join('\n'),
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignScript };
