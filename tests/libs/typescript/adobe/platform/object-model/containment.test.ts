import { assert, describe, it } from '@effect/vitest';
import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { preserveProperties } from '@rasm/object-model/preserve-properties';
import { Specifier } from '@rasm/object-model/specifier';
import { Effect, Fiber, Option, Struct } from 'effect';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const NAME_KEY = { name: ({ name }: { readonly name?: string }) => name };
const ID_KEY = { id: ({ id }: { readonly id: unknown }) => id };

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
    document: Containment.kind({ items: ({ documents }: typeof APPLICATION) => documents, key: NAME_KEY }),
    page: Containment.kind({ items: ({ pages }: { readonly pages: ArrayLike<{ readonly name?: string; readonly parent: () => object }> }) => pages, base: 1, key: NAME_KEY, owner: ({ parent }) => parent() }),
    layer: Containment.kind({ items: ({ layers }: typeof ART) => layers, key: NAME_KEY, nested: true, owner: ({ parent }) => parent() }),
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
        { specifier: '(/document[7]/page[0] to /document[0]/page[1])', subject: 'range', candidates: [] },
    ])(
        'refuses $specifier as a missing $subject among $candidates',
        Effect.fnUntraced(function* ({ specifier, subject, candidates }) {
            assert.deepStrictEqual(yield* refuse(DOCUMENTS, specifier), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject, query: specifier, candidates });
        }),
    );

    it.effect(
        'finds an item by the lookup its kind states',
        Effect.fnUntraced(function* () {
            const unlisted = new Swatch();
            const swatch = Containment.kind({ items: ({ swatches }: typeof palette) => swatches, key: NAME_KEY, by: { name: (owner, name) => (owner === palette && name === 'Copper' ? unlisted : undefined) } });
            assert.strictEqual(yield* resolve(new Containment(palette, { swatch }), '/swatch[@name="Copper"]'), unlisted);
        }),
    );

    it.effect.each([
        { outcome: 'answers nothing', lookup: () => undefined },
        { outcome: 'throws', lookup: unavailable },
    ])(
        'refuses a listed item whose lookup $outcome',
        Effect.fnUntraced(function* ({ lookup }) {
            const swatch = Containment.kind({ items: ({ swatches }: typeof palette) => swatches, key: NAME_KEY, by: { name: lookup } });
            assert.deepStrictEqual(yield* refuse(new Containment(palette, { swatch }), '/swatch[@name="Copper"]'), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: 'swatch', query: '/swatch[@name="Copper"]', candidates: ['Copper'] });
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
            assert.deepStrictEqual(yield* refuse(containment, '/@active[0]'), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: '@active', query: '/@active[0]', candidates: [] });
        }),
    );

    it.effect(
        'ends a nested search through an object that holds itself',
        Effect.fnUntraced(function* () {
            const layer = { name: 'Loop' };
            const containment = new Containment(layer, { layer: Containment.kind({ items: (owner: typeof layer) => [owner], nested: true, key: NAME_KEY }) });
            assert.deepStrictEqual(yield* refuse(containment, '/layer[@name="Ink"]'), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: 'layer', query: '/layer[@name="Ink"]', candidates: ['Loop'] });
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

describe('Containment of a host that answers its collections as promises', () => {
    const clip = { name: 'Harbor.mov', getId: () => 'c1', getParentBin: () => footage };
    const footage = { name: 'Footage', getId: () => 'b1', getParentBin: (): object => project, getItems: () => Promise.resolve([clip]) };
    const project = { name: 'Reel', getItems: (): Promise<readonly (typeof clip | typeof footage)[]> => Promise.resolve([footage]) };
    const byId = { id: ({ getId }: { readonly getId: () => string }) => getId() };
    const bins = new Containment(
        { getActiveProject: () => Promise.resolve(project) },
        {
            project: Containment.kind({ property: ({ getActiveProject }: { readonly getActiveProject: () => Promise<typeof project> }) => getActiveProject(), is: (value): value is typeof project => value === project }),
            projectItem: Containment.kind({ items: (owner: { readonly getItems?: typeof project.getItems }) => owner.getItems?.(), key: byId, nested: true, is: (value): value is typeof clip | typeof footage => 'getId' in value, owner: ({ getParentBin }) => getParentBin() }),
        },
    );

    it.effect.each([
        { specifier: '/project', expected: project },
        { specifier: '/project/projectItem[0]', expected: footage },
        { specifier: '/project/projectItem[@id="c1"]', expected: clip },
        { specifier: '/project/projectItem[@id="b1"]/projectItem[@id="c1"]', expected: clip },
    ])(
        'finds the object $specifier names, waiting for each step',
        Effect.fnUntraced(function* ({ specifier, expected }) {
            assert.strictEqual(yield* resolve(bins, specifier), expected);
        }),
    );

    it.effect(
        'names a nested object by a key its host reads through a method, and finds it again',
        Effect.fnUntraced(function* () {
            const { specifier } = yield* Effect.fromOption(bins.reference(clip));
            assert.strictEqual(specifier, '/project/projectItem[@id="b1"]/projectItem[@id="c1"]');
            assert.strictEqual(yield* resolve(bins, specifier), clip);
        }),
    );

    it.effect(
        'refuses a key no item holds with the keys there are',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* refuse(bins, '/project/projectItem[@id="c9"]'), { _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: 'projectItem', query: '/project/projectItem[@id="c9"]', candidates: ['b1'] });
        }),
    );

    it.effect(
        'refuses a step whose promise the host rejects as missing',
        Effect.fnUntraced(function* () {
            const offline = new Containment({}, { clip: Containment.kind({ items: () => Promise.reject(new Error('project closed')), key: byId }) });
            assert.deepStrictEqual((yield* refuse(offline, '/clip[0]')).reason, { _tag: 'Missing' });
        }),
    );

    it('names no item by its position in a list only a promise holds', () => {
        const unnamed = { typename: 'Marker' };
        assert.deepStrictEqual(new Containment({}, { marker: Containment.kind({ items: () => Promise.resolve([unnamed]) }) }).reference(unnamed), Option.none());
    });

    it.effect.each([
        { subject: 'a promise of an object behind a promise', body: '(async function () { return (await resolve(\'/project/projectItem[@id="c1"]\')).name; })', expected: Option.some('Harbor.mov') },
        { subject: 'the object itself where no promise stands in its way', body: "(function () { return resolve('/').getActiveProject === undefined; })", expected: Option.some(false) },
    ])(
        'hands a body $subject',
        Effect.fnUntraced(function* ({ body, expected }) {
            assert.deepStrictEqual(yield* bins.evaluate(body), expected);
        }),
    );

    it.effect(
        'refuses a body whose resolved promise finds nothing, by the message of the search',
        Effect.fnUntraced(function* () {
            const failure = yield* Effect.flip(bins.evaluate('(async function () {\n    return await resolve(\'/project/projectItem[@id="c9"]\');\n})'));
            assert.include(failure.message, 'projectItem');
        }),
    );
});

describe('Containment host reads', () => {
    const makeLayers = () => {
        const layers = ['Ink', 'Art', 'Type', 'Paper'].map((name) => ({ typename: 'Layer', name }));
        const onRead = vi.fn<(field: string) => void>();
        const root = {
            layers: new Proxy(layers, {
                get: (target, field, receiver) => {
                    onRead(String(field));
                    const item: unknown = Reflect.get(target, field, receiver);
                    return item;
                },
            }),
        };
        return { layers, onRead, containment: new Containment(root, { layer: Containment.kind({ items: (owner: typeof root) => owner.layers, key: NAME_KEY }) }) };
    };

    it.effect.each([
        { specifier: '/layer[1]', items: ['1'] },
        { specifier: '/layer[-1]', items: ['3'] },
        { specifier: '/layer[@name="Art"]', items: ['0', '1'] },
    ])(
        'reads only items $items of a list to find $specifier',
        Effect.fnUntraced(function* ({ specifier, items }) {
            const { onRead, containment } = makeLayers();
            yield* resolve(containment, specifier);
            assert.deepStrictEqual(
                onRead.mock.calls.flat().filter((field) => /^\d+$/v.test(field)),
                items,
            );
        }),
    );

    it('names keyed objects without reading their list', () => {
        const { layers, onRead, containment } = makeLayers();
        assert.deepStrictEqual(
            layers.map((layer) => Option.map(containment.reference(layer), Struct.get('specifier'))),
            layers.map(({ name }) => Option.some(`/layer[@name="${name}"]`)),
        );
        assert.isEmpty(onRead.mock.calls);
    });
});

describe('Containment.reference', () => {
    it.effect.each([
        { subject: 'the root', value: APPLICATION, expected: { type: 'Object', name: Option.none(), specifier: '/' } },
        { subject: 'a document named with a quote, the range word, and a bracket', value: PLAN, expected: { type: 'Document', name: Option.some(PLAN.name), specifier: String.raw`/document[@name="Plan \"B\" to print]"]` } },
        { subject: 'a named page', value: SECOND, expected: { type: 'Page', name: Option.some('ii'), specifier: '/document[@name="cover.indd"]/page[@name="ii"]' } },
        { subject: 'a page without a name', value: UNNAMED, expected: { type: 'Page', name: Option.none(), specifier: '/document[@name="cover.indd"]/page[2]' } },
        { subject: 'a layer inside a layer', value: INK, expected: { type: 'Layer', name: Option.some('Ink'), specifier: '/document[@name="cover.indd"]/layer[@name="Art"]/layer[@name="Ink"]' } },
    ])(
        'names $subject by a specifier that finds it again',
        Effect.fnUntraced(function* ({ value, expected }) {
            assert.deepStrictEqual(DOCUMENTS.reference(value), Option.some({ ...expected, valid: true }));
            assert.strictEqual(yield* resolve(DOCUMENTS, expected.specifier), value);
        }),
    );

    it('names a class instance by its constructor when it states no typename', () => {
        const copper = new Swatch();
        const containment = new Containment({}, { swatch: Containment.kind({ items: () => [copper], key: NAME_KEY }) });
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
            const containment = new Containment({}, { swatch: Containment.kind({ items: () => [swatch], key: ID_KEY }) });
            assert.deepStrictEqual(containment.reference(swatch), Option.some({ type: 'Swatch', name: Option.none(), specifier: '/swatch[@id="Copper 7"]', valid: true }));
            assert.strictEqual(yield* resolve(containment, '/swatch[@id="Copper 7"]'), swatch);
        }),
    );

    it('names an object by its index when its identifier throws', () => {
        const unreadable = { typename: 'Swatch', id: { toString: unavailable } };
        const readable = { typename: 'Swatch', id: { toString: () => 'Ink' } };
        const containment = new Containment({}, { swatch: Containment.kind({ items: () => [readable, unreadable], key: ID_KEY }) });
        assert.deepStrictEqual(containment.reference(unreadable), Option.some({ type: 'Swatch', name: Option.none(), specifier: '/swatch[1]', valid: true }));
    });

    it.each([
        { cause: 'no kind matches its class', kinds: {} },
        { cause: 'its owner is itself', kinds: { swatch: Containment.kind({ items: () => [new Swatch()], owner: (value) => value }) } },
        { cause: 'its kind test throws', kinds: { swatch: Containment.kind({ items: () => [new Swatch()], is: (_value): _value is Swatch => unavailable() }) } },
        { cause: 'its owner throws', kinds: { swatch: Containment.kind({ items: () => [new Swatch()], owner: unavailable }) } },
        { cause: 'its owner does not hold it', kinds: { swatch: Containment.kind({ items: (): readonly Swatch[] => [] }) } },
    ])('names no object when $cause', ({ kinds }) => {
        assert.deepStrictEqual(new Containment<string>({}, kinds).reference(new Swatch()), Option.none());
    });
});

describe('Containment.evaluate', () => {
    it.effect(
        'names the body line an error was built on when the body read its stack before throwing',
        Effect.fnUntraced(function* () {
            const failure = yield* Effect.flip(new Containment({}, {}).evaluate("(function body() {\n    const first = 1;\n    const error = new Error('early ' + first);\n    void error.stack;\n    throw error;\n})"));
            assert.instanceOf(failure, ObjectModelError);
            assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Thrown', line: Option.some(3) }, 'early 1']);
        }),
    );

    it.effect(
        'refuses evaluated code that is no body function',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual((yield* Effect.flip(new Containment({}, {}).evaluate('42'))).reason, { _tag: 'Invalid' });
        }),
    );

    it.effect(
        'names the line of each of two bodies that run at once, the one that fails last included',
        Effect.fnUntraced(function* () {
            const gates = { first: Promise.withResolvers<void>(), last: Promise.withResolvers<void>() };
            const containment = new Containment({}, {});
            const bodies = ["(async function () {\n    await first.promise;\n    throw new Error('first');\n})", "(async function () {\n    await last.promise;\n\n\n    throw new Error('last');\n})"];
            const running = yield* Effect.forEach(bodies, (body) => Effect.flip(containment.evaluate(body, { scope: gates })), { concurrency: 'unbounded' }).pipe(Effect.forkChild({ startImmediately: true }));
            gates.first.resolve();
            yield* Effect.yieldNow;
            gates.last.resolve();
            assert.deepStrictEqual(
                (yield* Fiber.join(running)).map((failure) => failure.reason),
                [
                    { _tag: 'Thrown', line: Option.some(3) },
                    { _tag: 'Thrown', line: Option.some(5) },
                ],
            );
        }),
    );

    it.effect(
        'runs an async body under the step wrapper, resolves object specifiers, and encodes undefined fields and non-finite numbers',
        Effect.fnUntraced(function* () {
            const root = { document: { title: 'Plan' } };
            const result = yield* new Containment(root, {}).evaluate("(async function () { return { title: resolve('/document').title, pages: [undefined, Infinity], missing: undefined }; })", { step: (run) => preserveProperties(root.document, { title: 'During' }).pipe(Effect.andThen(run), Effect.scoped) });
            assert.deepStrictEqual(result, Option.some({ title: 'During', pages: [null, null] }));
            assert.strictEqual(root.document.title, 'Plan');
        }),
    );

    it.effect.each([
        { subject: 'a name that is no identifier', scope: { 'page-size': 1, tint: 40 }, body: '() => tint', expected: 40 },
        { subject: 'a name that would run as a parameter', scope: { 'tint = leak()': 1, leak: () => assert.fail('ran a name') }, body: '() => typeof tint', expected: 'undefined' },
        { subject: 'the name of a global', scope: { parseInt: () => 'own' }, body: "() => parseInt('3')", expected: 'own' },
        { subject: 'a name every object inherits', scope: {}, body: '() => constructor === globalThis.constructor', expected: true },
        { subject: 'a name the body assigns', scope: { tint: 40 }, body: '() => { tint = 5; return tint; }', expected: 5 },
        { subject: 'a name the body declares', scope: { tint: 40 }, body: 'var tint = 5; (() => tint)', expected: 5 },
        { subject: 'a strict body', scope: { tint: 40 }, body: "'use strict'; (() => tint)", expected: 40 },
    ])(
        'gives a body $subject of its scope and leaves the caller its values',
        Effect.fnUntraced(function* ({ scope, body, expected }) {
            const originalScope = { ...scope };
            assert.deepStrictEqual(yield* new Containment({}, {}).evaluate(body, { scope }), Option.some(expected));
            assert.deepStrictEqual(scope, originalScope);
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
