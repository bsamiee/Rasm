import { compileFunction } from 'node:vm';
import { suppressDialogs } from '@rasm/acrobat/suppress-dialogs.es5';
import { Workload } from '@rasm/bench/workload';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { Array, identity, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const readFields = compileFunction(
    `var fields = [];
for (var index = 0; index < doc.numFields; index++) fields.push(doc.getField(doc.getNthFieldName(index)));
return { result: { alert: host.app.alert('Inspect fields', 0, 2), fields: fields } };`,
    ['host', 'doc'],
);

// --- [MODELS] --------------------------------------------------------------------------

const decodeReply = Schema.decodeSync(Schema.fromJsonString(Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const openDialog = () => {
    throw new Error('Acrobat opened a dialog');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/acrobat', () => {
    it('form fields read by a script with dialogs suppressed', async ({ bench, random }) => {
        await Workload.measure(
            bench,
            [50, 500].map((count) => {
                const source = random.fork(`fields ${count}`);
                const fields = Array.makeBy(count, (index) => ({ name: `Page${Math.floor(index / 10) + 1}.Field${index}`, value: `Lot ${source.int(1000, 9999)} — Étage ${index + 1}`, readonly: index % 5 === 0, rect: [72, 700 - (index % 10) * 28, 280, 718 - (index % 10) * 28] }));
                const byName = new Map(fields.map((field) => [field.name, field]));
                const doc = { path: '/specs/form.pdf', dirty: false, numPages: Math.ceil(count / 10), numFields: count, getNthFieldName: (index: number) => fields[index]?.name, getField: (name: string) => byName.get(name), saveAs: openDialog };
                return [count, { fields, doc, host: { app: { alert: openDialog, execMenuItem: openDialog, activeDocs: [doc] }, event: {}, security: {}, spell: {}, util: {}, Report: {} } }] as const;
            }),
            (workload) => [
                workload('suppressDialogs+ExtendScriptHost.reply fields', {
                    work: ({ host, doc }) => {
                        const { root, wrap, unwrap } = suppressDialogs(host);
                        return encodeURIComponent(ExtendScriptHost.reply(() => Reflect.apply(readFields, undefined, [root, wrap(doc)]), { replace: unwrap }));
                    },
                    verify: (reply, { fields }) => assert.deepStrictEqual(decodeReply(decodeURIComponent(reply)), { _tag: 'Value', value: { result: { alert: 3, fields } } }),
                    cost: identity,
                }),
            ],
        );
    });
});
