import { suppressDialogs } from '@rasm/acrobat/suppress-dialogs.es5';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Equivalence, Option, Predicate, Schema, Struct } from 'effect';
import { describe, it, type RandomSource } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const decodeCount = Schema.decodeUnknownSync(Schema.Int);
const FormReply = Schema.fromJsonString(
    Schema.TaggedStruct('Value', {
        value: Schema.Struct({
            result: Schema.Struct({
                alert: Schema.Int,
                fields: Schema.Array(
                    Schema.Struct({
                        name: Schema.String,
                        value: Schema.String,
                        readonly: Schema.Boolean,
                        rect: Schema.Array(Schema.Finite),
                    }),
                ),
            }),
        }),
    }),
);
const decodeReply = Schema.decodeSync(FormReply);
const isSameReply = Schema.toEquivalence(FormReply);
const isIdentical = Equivalence.Array(Equivalence.strictEqual<unknown>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const dialog = () => {
    throw new Error('Acrobat host dialog invoked instead of suppressed');
};

const buildForm = (count: number, random: RandomSource) => {
    const fields = Array.makeBy(count, (index) => ({
        name: `Page${Math.floor(index / 10) + 1}.Field${index}`,
        value: `Lot ${random.int(1000, 9999)} — Étage ${index + 1}`,
        readonly: index % 5 === 0,
        rect: [72, 700 - (index % 10) * 28, 280, 718 - (index % 10) * 28],
    }));
    const byName = new Map(fields.map((field): [string, typeof field] => [field.name, field]));
    const doc = {
        path: '/specs/form.pdf',
        dirty: false,
        numPages: Math.ceil(count / 10),
        numFields: count,
        getNthFieldName: (index: number) => fields[index]?.name,
        getField: (name: string) => byName.get(name),
        saveAs: dialog,
    };
    const app = { alert: dialog, execMenuItem: dialog, activeDocs: [doc] };
    return { root: { app, event: {}, security: {}, spell: {}, util: {}, Report: {} }, doc, fields };
};

const member = (target: unknown, key: string): unknown => Reflect.get(Option.getOrThrow(Option.liftPredicate(target, Predicate.isObject)), key);

const invoke = (target: unknown, key: string, args: readonly unknown[]): unknown => Reflect.apply(Option.getOrThrow(Option.liftPredicate(member(target, key), Predicate.isFunction)), target, args);

const wrapForm = ({ root, doc }: ReturnType<typeof buildForm>) => {
    const membrane = suppressDialogs(root);
    return { membrane, app: member(membrane.root, 'app'), doc: membrane.wrap(doc) };
};

const readFields = (doc: unknown) => Array.makeBy(decodeCount(member(doc, 'numFields')), (index) => invoke(doc, 'getField', [invoke(doc, 'getNthFieldName', [index])]));

const marshal = (fixture: ReturnType<typeof buildForm>) => {
    const { membrane, app, doc } = wrapForm(fixture);
    return encodeURIComponent(ExtendScriptHost.reply(() => ({ result: { alert: invoke(app, 'alert', ['Inspect fields', 0, 2]), fields: readFields(doc) } }), { replace: membrane.unwrap }));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/acrobat headless CARO form marshaling', () => {
    it('wraps, traverses, unwraps, and marshals a complete hierarchical form reply', async ({ bench, random }) => {
        const rows = Array.map(Array.make(10, 500), (count) => {
            const form = buildForm(count, random.fork(String(count)));
            return [
                BenchmarkCase.sync(bench, `acrobat.caro wrap+marshal ${count} fields`, {
                    work: () => marshal(form),
                    validate: (reply) => isSameReply(decodeReply(decodeURIComponent(reply)), { _tag: 'Value', value: { result: { alert: 3, fields: form.fields } } }),
                }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });

    it('reads form values through a warm membrane of already wrapped field objects', async ({ bench, random }) => {
        const rows = Array.map(Array.make(10, 500), (count) => {
            const form = buildForm(count, random.fork(String(count)));
            const fields = readFields(wrapForm(form).doc);
            return [
                BenchmarkCase.sync(bench, `acrobat.membrane warm read ${count} wrapped fields`, {
                    work: () => fields.map((field) => member(field, 'value')),
                    validate: (values) => isIdentical(values, form.fields.map(Struct.get('value'))),
                }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });
});
