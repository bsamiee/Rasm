import { suppressDialogs } from '@rasm/acrobat/suppress-dialogs.es5';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Option, Predicate, Schema, Struct } from 'effect';
import { assert, describe, it, type RandomSource } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(10, 500);

// --- [MODELS] --------------------------------------------------------------------------

const decodeCount = Schema.decodeUnknownSync(Schema.Int);
const decodeReply = Schema.decodeSync(
    Schema.fromJsonString(
        Schema.TaggedStruct('Value', {
            value: Schema.Struct({
                result: Schema.Struct({
                    alert: Schema.Int,
                    fields: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.String, readonly: Schema.Boolean, rect: Schema.Array(Schema.Finite) })),
                }),
            }),
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const dialog = () => {
    throw new Error('Acrobat host dialog invoked instead of suppressed');
};

const form = (count: number, random: RandomSource) => {
    const fields = Array.makeBy(count, (index) => ({
        name: `Page${Math.floor(index / 10) + 1}.Field${index}`,
        value: `Lot ${random.int(1000, 9999)} — Étage ${index + 1}`,
        readonly: index % 5 === 0,
        rect: [72, 700 - (index % 10) * 28, 280, 718 - (index % 10) * 28],
    }));
    const byName = new Map(Array.map(fields, (field): [string, typeof field] => [field.name, field]));
    const doc = {
        path: '/specs/form.pdf',
        dirty: false,
        numPages: Math.ceil(count / 10),
        numFields: count,
        getNthFieldName: (index: number) => fields[index]?.name,
        getField: (name: string) => byName.get(name),
        saveAs: dialog,
    };
    return { root: { app: { alert: dialog, execMenuItem: dialog, activeDocs: [doc] }, event: {}, security: {}, spell: {}, util: {}, Report: {} }, doc, fields };
};

const member = (target: unknown, key: string): unknown => Reflect.get(Option.getOrThrow(Option.liftPredicate(target, Predicate.isObject)), key);

const invoke = (target: unknown, key: string, args: readonly unknown[]): unknown => Reflect.apply(Option.getOrThrow(Option.liftPredicate(member(target, key), Predicate.isFunction)), target, args);

const wrapForm = ({ root, doc }: ReturnType<typeof form>) => {
    const membrane = suppressDialogs(root);
    return { membrane, app: member(membrane.root, 'app'), doc: membrane.wrap(doc) };
};

const readFields = (doc: unknown) => Array.makeBy(decodeCount(member(doc, 'numFields')), (index) => invoke(doc, 'getField', [invoke(doc, 'getNthFieldName', [index])]));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/acrobat', () => {
    it('CARO membrane wrap, reply marshaling, and warm field reads', async ({ bench, random }) => {
        const rows = Array.map(SIZES, (count) => {
            const fixture = form(count, random.fork(String(count)));
            const warm = readFields(wrapForm(fixture).doc);
            return [
                BenchmarkCase.sync(bench, `suppressDialogs+reply ${count} fields`, {
                    work: () => {
                        const { membrane, app, doc } = wrapForm(fixture);
                        return encodeURIComponent(ExtendScriptHost.reply(() => ({ result: { alert: invoke(app, 'alert', ['Inspect fields', 0, 2]), fields: readFields(doc) } }), { replace: membrane.unwrap }));
                    },
                    validate: (reply) => assert.deepStrictEqual(decodeReply(decodeURIComponent(reply)), { _tag: 'Value', value: { result: { alert: 3, fields: fixture.fields } } }),
                }),
                BenchmarkCase.sync(bench, `suppressDialogs.wrap warm read ${count} fields`, {
                    work: () => Array.map(warm, (field) => member(field, 'value')),
                    validate: (values) => assert.deepStrictEqual(values, Array.map(fixture.fields, Struct.get('value'))),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
