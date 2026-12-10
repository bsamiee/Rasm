import { suppressDialogs } from '@rasm/acrobat/suppress-dialogs.es5';
import { ExtendScriptHost } from '@rasm/extendscript/host.es5';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Prng } from '@rasm/testing/bench/prng';
import { Sink } from '@rasm/testing/bench/sink';
import { Array, Option, Predicate, Result, Schema } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const decodeCount = Schema.decodeUnknownSync(Schema.Int);
const decodeRefusal = Schema.decodeUnknownSync(Schema.TaggedStruct('IllegalArgument', { message: Schema.String }));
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const dialog = () => {
    throw new Error('Acrobat host dialog invoked instead of suppressed');
};

const buildForm = (count: number) => {
    const rng = Prng.lcg(2026);
    const fields = Array.makeBy(count, (index) => ({
        name: `Page${Math.floor(index / 10) + 1}.Field${index}`,
        value: `Lot ${rng.nextInt(1000, 9999)} — Étage ${index + 1}`,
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
    it('wraps, traverses, unwraps, and marshals a complete hierarchical form reply', async ({ bench }) => {
        const forms = [buildForm(10), buildForm(500)];
        forms.forEach((form) => {
            const { membrane, app, doc } = wrapForm(form);
            expect(readFields(doc).map(membrane.unwrap)).toEqual(form.fields);
            Oracle.verify(
                'acrobat.caro.unwrap-identity',
                readFields(doc).every((field, index) => membrane.unwrap(field) === form.fields[index]),
            );
            expect(Schema.decodeSync(FormReply)(decodeURIComponent(marshal(form)))).toEqual({ _tag: 'Value', value: { result: { alert: 3, fields: form.fields } } });
            expect(Result.try({ try: () => invoke(app, 'execMenuItem', ['SaveAs']), catch: decodeRefusal })).toEqual(Result.fail({ _tag: 'IllegalArgument', message: 'execMenuItem SaveAs opens a dialog' }));
        });
        const registrations = forms.map((fixture) => bench(`acrobat.caro wrap+marshal ${fixture.fields.length} fields`, () => Sink.consume(marshal(fixture))));
        const results = await bench.compare(...registrations);
        Oracle.scale(results, registrations);
    });

    it('reads form values through a warm membrane of already wrapped field objects', async ({ bench }) => {
        const workloads = [10, 500].map((count) => {
            const fixture = buildForm(count);
            const { doc } = wrapForm(fixture);
            const fields = readFields(doc);
            const read = () => fields.map((field) => member(field, 'value'));
            expect(read()).toEqual(fixture.fields.map(({ value }) => value));
            return { count, read };
        });
        const registrations = workloads.map(({ count, read }) => bench(`acrobat.membrane warm read ${count} wrapped fields`, () => Sink.consume(read())));
        const results = await bench.compare(...registrations);
        Oracle.scale(results, registrations);
    });
});
