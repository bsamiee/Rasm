import type { InDesignDOMObject } from 'adobe:indesign';
import { runInUndoStep } from '#/scripting/undo.shared';

// --- [OPERATIONS] ----------------------------------------------------------------------

const reference = (value: object) => {
    const held: Partial<Pick<InDesignDOMObject<unknown>, 'constructorName' | 'isValid' | 'toSpecifier'>> & { readonly name?: unknown } = value;
    const specifier = held.toSpecifier?.();
    return specifier === undefined || held.constructorName === undefined || held.isValid === undefined ? undefined : { type: held.constructorName, specifier, valid: held.isValid, ...(held.isValid && typeof held.name === 'string' ? { name: held.name } : {}) };
};
const DoScriptEnvelope = {
    language: 'USLg',
    offset: 2,
    wrap: (body: string, host: string, label: string) =>
        [
            `(() => { const { script } = require('uxp'); const answer = (reply) => script.setResult(encodeURIComponent(reply)); try {`,
            `const around = ${String(runInUndoStep)}; const hosted = require('indesign'); const prepare = Error.prepareStackTrace; const lines = [];`,
            host,
            `Error.prepareStackTrace = (error, frames) => { lines.push(...frames.filter((frame) => frame.getScriptNameOrSourceURL() === 'body.js').map((frame) => frame.getLineNumber())); return String(error); };`,
            `try { answer(host.reply(() => around(hosted, () => { let value; try { value = new Function(${JSON.stringify(`return ${body}\n//# sourceURL=body.js`)})()(); } catch (error) { void error?.stack; throw { message: String(error?.message ?? error), number: error?.number, line: lines[0] }; }`,
            `if (typeof value?.then === 'function') { value.then(undefined, () => undefined); throw { _tag: 'IllegalArgument', message: 'body returned a promise, a do script body runs synchronously' }; } return { result: value }; }, ${JSON.stringify(label)}), { reference: ${String(reference)} }));`,
            `} finally { Error.prepareStackTrace = prepare; } } catch (error) { answer(JSON.stringify({ _tag: 'Thrown', message: String(error?.message ?? error), number: error?.number })); } })();`,
        ].join('\n'),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DoScriptEnvelope };
