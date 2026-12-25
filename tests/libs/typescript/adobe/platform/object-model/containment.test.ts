import { assert, describe, it } from '@effect/vitest';
import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { preserve } from '@rasm/object-model/preserve';
import { Specifier } from '@rasm/object-model/specifier';
import { watchedReads } from '@rasm/testing-adobe/watched-reads';
import { Array, Effect, Option, Record, Schema, Struct } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const NAMED = Schema.Struct({ name: Schema.String });
const IDENTIFIED = Schema.Struct({ id: Schema.Unknown });

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolve = (containment: Containment, specifier: string) =>
    Specifier.parse(specifier).pipe(
        Effect.orDie,
        Effect.flatMap((parsed) => containment.resolve(parsed)),
    );
const refuse = (containment: Containment, specifier: string) => resolve(containment, specifier).pipe(Effect.flip, Effect.map(Struct.pick(['_tag', 'reason', 'subject', 'query', 'candidates'])));

// --- [FIXTURES] ------------------------------------------------------------------------

const FIRST = { typename: 'Page', name: 'i', parent: (): object => COVER };
const SECOND = { typename: 'Page', name: 'ii', parent: (): object => COVER };
const UNNAMED = { typename: 'Page', parent: (): object => COVER };
const INK = { typename: 'Layer', name: 'Ink', layers: [], parent: (): object => ART };
const ART = { typename: 'Layer', name: 'Art', layers: [INK], parent: (): object => COVER };
const COVER = { typename: 'Document', name: 'cover.indd', pages: { length: 3, 1: FIRST, 2: SECOND, 3: UNNAMED }, layers: [ART] };
const PLAN = { typename: 'Document', name: 'Plan "B" to print]', pages: { length: 0 }, layers: [] };
const APPLICATION = { documents: [COVER, PLAN] };
const DOCUMENTS = new Containment(APPLICATION, {
    document: Containment.kind({ items: ({ documents }: typeof APPLICATION) => documents, key: NAMED }),
    page: Containment.kind({ items: ({ pages }: { readonly pages: ArrayLike<{ readonly name?: string; readonly parent: () => object }> }) => pages, base: 1, key: NAMED, owner: ({ parent }) => parent() }),
    layer: Containment.kind({ items: ({ layers }: typeof ART) => layers, key: NAMED, nested: true, owner: ({ parent }) => parent() }),
});

class Swatch {
    readonly name = 'Copper';
}

const unavailable = (): never => {
    throw new Error('host unavailable');
};

// --- [TESTS] ---------------------------------------------------------------------------

describe('Containment.resolve', () => {
    const copper = new Swatch();
    const palette = { swatches: [copper] };

    it.effect.each([
        { specifier: '/', expected: APPLICATION },
        { specifier: '/document[@name="cover.indd"]/page[-1]', expected: UNNAMED },
        { specifier: '/document[0]/page[-3]', expected: FIRST },
        { specifier: '/document[0]/page[1]', expected: SECOND },
        { specifier: '/document[@name="cover.indd"]/layer[@name="Ink"]', expected: INK },
    ])(
        'finds the object $specifier names',
        Effect.fnUntraced(function* ({ specifier, expected }) {
            assert.strictEqual(yield* resolve(DOCUMENTS, specifier), expected);
        }),
    );

    it.effect.each([
        { specifier: '/document[@name="back.indd"]', subject: 'document', candidates: [COVER.name, PLAN.name] },
        { specifier: '/document[0]/page[-4]', subject: 'page among indexes 0 to 2', candidates: [] },
        { specifier: '/document[0]/page[3]', subject: 'page among indexes 0 to 2', candidates: [] },
        { specifier: '/document[1]/page[0]', subject: 'page', candidates: [] },
        { specifier: '/folder[0]', subject: 'folder', candidates: ['document', 'page', 'layer'] },
        { specifier: '(/document[0]/page[0] to /document[0]/page[1])', subject: 'range', candidates: [] },
    ])(
        'refuses $specifier as a missing $subject among $candidates',
        Effect.fnUntraced(function* ({ specifier, subject, candidates }) {
            assert.deepStrictEqual(yield* refuse(DOCUMENTS, specifier), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject, query: Option.some(specifier), candidates });
        }),
    );

    it.effect(
        'finds an item by the lookup its kind states',
        Effect.fnUntraced(function* () {
            const unlisted = new Swatch();
            const swatch = Containment.kind({ items: ({ swatches }: typeof palette) => swatches, key: NAMED, by: { name: (owner, name) => (owner === palette && name === 'Copper' ? unlisted : undefined) } });
            assert.strictEqual(yield* resolve(new Containment(palette, { swatch }), '/swatch[@name="Copper"]'), unlisted);
        }),
    );

    it.effect.each([
        { outcome: 'answers nothing', lookup: () => undefined },
        { outcome: 'throws', lookup: unavailable },
    ])(
        'refuses a listed item whose lookup $outcome',
        Effect.fnUntraced(function* ({ lookup }) {
            const swatch = Containment.kind({ items: ({ swatches }: typeof palette) => swatches, key: NAMED, by: { name: lookup } });
            assert.deepStrictEqual(yield* refuse(new Containment(palette, { swatch }), '/swatch[@name="Copper"]'), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: 'swatch', query: Option.some('/swatch[@name="Copper"]'), candidates: ['Copper'] });
        }),
    );

    it.effect.each(['/metadata', '/@metadata'])(
        'reads %s from its owner when no kind declares it',
        Effect.fnUntraced(function* (specifier) {
            const metadata = { name: 'Cover' };
            assert.strictEqual(yield* resolve(new Containment({ metadata }, {}), specifier), metadata);
        }),
    );

    it.effect(
        'refuses an index into a single property',
        Effect.fnUntraced(function* () {
            const containment = new Containment(palette, { '@active': Containment.kind({ property: ({ swatches }: typeof palette) => swatches[0] }) });
            assert.strictEqual(yield* resolve(containment, '/@active'), copper);
            assert.deepStrictEqual(yield* refuse(containment, '/@active[0]'), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: '@active', query: Option.some('/@active[0]'), candidates: [] });
        }),
    );

    it.effect(
        'ends a nested search through an object that holds itself',
        Effect.fnUntraced(function* () {
            const layer = { name: 'Loop' };
            const containment = new Containment(layer, { layer: Containment.kind({ items: (owner: typeof layer) => [owner], nested: true, key: NAMED }) });
            assert.deepStrictEqual(yield* refuse(containment, '/layer[@name="Ink"]'), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: 'layer', query: Option.some('/layer[@name="Ink"]'), candidates: ['Loop'] });
        }),
    );

    it.effect.each([
        { fault: 'a fractional length', specifier: '/swatch[0]', kinds: { swatch: Containment.kind({ items: () => ({ length: 1.5, 0: copper }) }) } },
        { fault: 'no collection', specifier: '/swatch[0]', kinds: { swatch: Containment.kind({ items: () => null }) } },
        { fault: 'a throwing collection', specifier: '/swatch[0]', kinds: { swatch: Containment.kind({ items: unavailable }) } },
        { fault: 'a throwing item', specifier: '/swatch[0]', kinds: { swatch: Containment.kind({ items: () => Object.defineProperty({ length: 1 }, 0, { get: unavailable }) }) } },
        { fault: 'a throwing property', specifier: '/@swatch', kinds: { '@swatch': Containment.kind({ property: unavailable }) } },
    ])(
        'refuses $specifier as missing when the host answers $fault',
        Effect.fnUntraced(function* ({ specifier, kinds }) {
            assert.deepStrictEqual((yield* refuse(new Containment<string>({}, kinds), specifier)).reason, { _tag: 'Missing' });
        }),
    );
});

describe('Containment host reads', () => {
    const listing = () => {
        const layers = ['Ink', 'Art', 'Type', 'Paper'].map((name) => ({ typename: 'Layer', name }));
        const read = vi.fn<(field: string) => void>();
        const root = {
            layers: watchedReads(
                Array.empty<(typeof layers)[number]>(),
                Record.fromIterableWith(layers.entries(), ([index, layer]) => [`${index}`, layer]),
                read,
            ),
        };
        return { layers, read, containment: new Containment(root, { layer: Containment.kind({ items: (owner: typeof root) => owner.layers, key: NAMED }) }) };
    };

    it.effect.each([
        { specifier: '/layer[1]', items: ['1'] },
        { specifier: '/layer[-1]', items: ['3'] },
        { specifier: '/layer[@name="Art"]', items: ['0', '1'] },
    ])(
        'reads only items $items of a list to find $specifier',
        Effect.fnUntraced(function* ({ specifier, items }) {
            const { read, containment } = listing();
            yield* resolve(containment, specifier);
            assert.deepStrictEqual(read.mock.calls.flat(), items);
        }),
    );

    it('names keyed objects without reading their list', () => {
        const { layers, read, containment } = listing();
        assert.deepStrictEqual(
            layers.map((layer) => Option.map(containment.reference(layer), Struct.get('specifier'))),
            layers.map(({ name }) => Option.some(`/layer[@name="${name}"]`)),
        );
        assert.isEmpty(read.mock.calls);
    });
});

describe('Containment.reference', () => {
    it.effect.each([
        { held: 'the root', value: APPLICATION, expected: { type: 'Object', name: Option.none(), specifier: '/' } },
        { held: 'a document named with a quote, the range word, and a bracket', value: PLAN, expected: { type: 'Document', name: Option.some(PLAN.name), specifier: String.raw`/document[@name="Plan \"B\" to print]"]` } },
        { held: 'a named page', value: SECOND, expected: { type: 'Page', name: Option.some('ii'), specifier: '/document[@name="cover.indd"]/page[@name="ii"]' } },
        { held: 'a page without a name', value: UNNAMED, expected: { type: 'Page', name: Option.none(), specifier: '/document[@name="cover.indd"]/page[2]' } },
        { held: 'a layer inside a layer', value: INK, expected: { type: 'Layer', name: Option.some('Ink'), specifier: '/document[@name="cover.indd"]/layer[@name="Art"]/layer[@name="Ink"]' } },
    ])(
        'names $held by a specifier that finds it again',
        Effect.fnUntraced(function* ({ value, expected }) {
            assert.deepStrictEqual(DOCUMENTS.reference(value), Option.some({ ...expected, valid: true }));
            assert.strictEqual(yield* resolve(DOCUMENTS, expected.specifier), value);
        }),
    );

    it('names a class instance by its constructor when it states no typename', () => {
        const copper = new Swatch();
        const containment = new Containment({}, { swatch: Containment.kind({ items: () => [copper], key: NAMED }) });
        assert.deepStrictEqual(containment.reference(copper), Option.some({ type: 'Swatch', name: Option.some('Copper'), specifier: '/swatch[@name="Copper"]', valid: true }));
    });

    it('names an object by a declared property over its raw member', () => {
        const active = { typename: 'Document', name: 'Art' };
        const root = { 'active-document': { typename: 'Document', name: 'Proof' }, current: active };
        const containment = new Containment(root, { '@active-document': Containment.kind({ property: ({ current }: typeof root) => current, is: (value): value is typeof active => value === active }) });
        assert.deepStrictEqual(containment.reference(active), Option.some({ type: 'Document', name: Option.some('Art'), specifier: '/@active-document', valid: true }));
    });

    it.effect(
        'names an object by the text of a host identifier',
        Effect.fnUntraced(function* () {
            const swatch = { typename: 'Swatch', id: { toString: () => 'Copper 7' } };
            const containment = new Containment({}, { swatch: Containment.kind({ items: () => [swatch], key: IDENTIFIED }) });
            assert.deepStrictEqual(containment.reference(swatch), Option.some({ type: 'Swatch', name: Option.none(), specifier: '/swatch[@id="Copper 7"]', valid: true }));
            assert.strictEqual(yield* resolve(containment, '/swatch[@id="Copper 7"]'), swatch);
        }),
    );

    it('names an object by its index when its identifier throws', () => {
        const unreadable = { typename: 'Swatch', id: { toString: unavailable } };
        const readable = { typename: 'Swatch', id: { toString: () => 'Ink' } };
        const containment = new Containment({}, { swatch: Containment.kind({ items: () => [readable, unreadable], key: IDENTIFIED }) });
        assert.deepStrictEqual(containment.reference(unreadable), Option.some({ type: 'Swatch', name: Option.none(), specifier: '/swatch[1]', valid: true }));
    });

    it.each([
        { cause: 'no kind matches its class', kinds: {} },
        { cause: 'its owner is itself', kinds: { swatch: Containment.kind({ items: () => [new Swatch()], owner: (value) => value }) } },
        { cause: 'its kind test throws', kinds: { swatch: Containment.kind({ items: () => [new Swatch()], is: (_value): _value is Swatch => unavailable() }) } },
        { cause: 'its owner throws', kinds: { swatch: Containment.kind({ items: () => [new Swatch()], owner: unavailable }) } },
    ])('names no object when $cause', ({ kinds }) => {
        assert.deepStrictEqual(new Containment<string>({}, kinds).reference(new Swatch()), Option.none());
    });
});

describe('Containment.evaluate', () => {
    it.effect(
        'names the body line an error was built on when the body read its stack before throwing',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(new Containment({}, {}).evaluate("(function body() {\n    const first = 1;\n    const error = new Error('early ' + first);\n    void error.stack;\n    throw error;\n})"));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Thrown', line: Option.some(3) }, 'early 1']);
        }),
    );

    it.effect(
        'refuses evaluated code that is no body function, and restores the stack hook',
        Effect.fnUntraced(function* () {
            const original: unknown = Reflect.get(Error, 'prepareStackTrace');
            const invalid = yield* Effect.flip(new Containment({}, {}).evaluate('42'));
            assert.deepStrictEqual([invalid.reason, Reflect.get(Error, 'prepareStackTrace')], [{ _tag: 'Invalid' }, original]);
        }),
    );

    it.effect(
        'runs an async body under the step wrapper, resolves object specifiers, and encodes undefined fields and non-finite numbers',
        Effect.fnUntraced(function* () {
            const root = { document: { title: 'Plan' } };
            const result = yield* new Containment(root, {}).evaluate("(async function () { return { title: resolve('/document').title, pages: [undefined, Infinity], missing: undefined }; })", { step: (run) => preserve(root.document, { title: 'During' }).pipe(Effect.andThen(run), Effect.scoped) });
            assert.deepStrictEqual(result, Option.some({ title: 'During', pages: [null, null] }));
            assert.strictEqual(root.document.title, 'Plan');
        }),
    );

    it.effect(
        'encodes an object resolved from containment as a portable reference',
        Effect.fnUntraced(function* () {
            const root = { document: { typename: 'Document', name: 'Plan' } };
            const containment = new Containment(root, { document: Containment.kind({ property: (owner: typeof root) => owner.document }) });
            assert.deepStrictEqual(yield* containment.evaluate("(function () { return resolve('/document'); })"), Option.some({ type: 'Document', specifier: '/document', name: 'Plan', valid: true }));
        }),
    );

    it.effect.each([
        { outcome: 'a circular result', body: '(function () { const self = {}; self.link = self; return self; })', reason: { _tag: 'Refused' } },
        { outcome: 'an asynchronous rejection', body: "(async function body() {\n await Promise.resolve();\n throw new Error('late');\n})", reason: { _tag: 'Thrown', line: Option.some(3) } },
    ] as const)(
        'answers $outcome as $reason',
        Effect.fnUntraced(function* ({ body, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(new Containment({}, {}).evaluate(body))).reason, reason);
        }),
    );

    it.effect(
        'encodes a return of undefined as an absent result, not null',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* new Containment({}, {}).evaluate('(function () {})'), Option.none());
        }),
    );
});
