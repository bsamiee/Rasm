import { assert, describe, expect, it } from '@effect/vitest';
import { Containment } from '@rasm/object-model/containment';
import { Specifier } from '@rasm/object-model/specifier';
import { Effect, Option, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOSTILE = ['Plan "B"', 'C:\\Proofs\\', String.raw`\u0041 stays text`, 'Plan to print', 'cut]here', '(open', '日本語'] as const;
const INK = { kind: 'layer', name: 'Ink', layers: { length: 0 } };
const ART = { kind: 'layer', name: 'Art', layers: { length: 1, 0: INK } };
const PAGES = [{ kind: 'page', name: 'i' }, { kind: 'page', name: 'ii' }, { kind: 'page' }] as const;
const COVER = { kind: 'document', name: 'cover.indd', pages: { length: 3, 1: PAGES[0], 2: PAGES[1], 3: PAGES[2] }, layers: { length: 1, 0: ART } };
const PROOF = { kind: 'document', name: 'Plan "B" to print]', pages: { length: 0 }, layers: { length: 0 } };
const OWNERS = new Map<object, object>([[INK, ART], [ART, COVER], ...PAGES.map((page) => [page, COVER] as const)]);
const ROOT = { documents: { length: 2, 0: COVER, 1: PROOF } };
const NAMED = Schema.Struct({ name: Schema.String });
class Swatch {
    readonly name: string;
    constructor(name: string) {
        this.name = name;
    }
}
const INKED = new Swatch('Ink');
const WARM = { typename: 'Tint', name: 'Warm' };
const PALETTE = { swatches: { length: 1, 0: INKED }, tints: { length: 1, 0: WARM } };
const CLASSED = new Containment(PALETTE, {
    swatch: Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: NAMED }),
    tint: Containment.kind({ items: ({ tints }: typeof PALETTE) => tints, key: NAMED }),
});
const HELD = new Containment(ROOT, {
    document: Containment.kind({ items: ({ documents }: typeof ROOT): { readonly length: number } => documents, key: NAMED, is: Schema.is(Schema.Struct({ kind: Schema.Literal('document'), name: Schema.String }))<object> }),
    page: Containment.kind({
        items: ({ pages }: typeof COVER): { readonly length: number } => pages,
        base: 1,
        key: NAMED,
        is: Schema.is(Schema.Struct({ kind: Schema.Literal('page'), name: Schema.optionalKey(Schema.String) }))<object>,
        owner: (value) => OWNERS.get(value),
    }),
    layer: Containment.kind({ items: ({ layers }: typeof ART): { readonly length: number } => layers, nested: true, key: NAMED, is: Schema.is(Schema.Struct({ kind: Schema.Literal('layer'), name: Schema.String }))<object>, owner: (value) => OWNERS.get(value) }),
});

// --- [MODELS] --------------------------------------------------------------------------

const Kind = Schema.Literals(['document', 'page_2', 'text-frame', '@activeDocument']);
const Step = Schema.Struct({
    separator: Schema.Literals(['/', '//']),
    kind: Kind,
    selector: Schema.optionalKey(Schema.Union([Schema.TaggedStruct('Index', { index: Schema.Int }), Schema.TaggedStruct('Key', { key: Schema.Literals(['name', 'id', 'offset', 'space key', 'parent/path']), value: Schema.Union([Schema.Int, Schema.String, Schema.Literals(HOSTILE)]) })])),
});
const Path = Schema.Union([Schema.Struct({ steps: Schema.Array(Step) }), Schema.Struct({ steps: Schema.NonEmptyArray(Step), end: Schema.NonEmptyArray(Step) })]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const walked = (specifier: string, containment: Containment = HELD) =>
    Schema.decodeEffect(Specifier.FromString)(specifier).pipe(
        Effect.orDie,
        Effect.flatMap((parsed) => containment.resolve(parsed)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Specifier, () => {
    it.prop(
        'reads back every path it writes, quotes, backslashes, escape-like text, and ranges included',
        { path: Path },
        ({ path }) => {
            const made = Specifier.make(path);
            assert.deepStrictEqual(Schema.decodeOption(Specifier.FromString)(made.path), Option.some(made));
        },
        { arbitrary: { seed: 2026 } },
    );

    it('reads a range whose first end names an object by a quoted name holding the range word', () => {
        assert.deepStrictEqual(
            Schema.decodeOption(Specifier.FromString)(String.raw`(/document[@name="Plan to \"B\""]/page[0] to /document[0]/page[-1])`),
            Option.some(
                Specifier.make({
                    steps: [
                        { separator: '/', kind: 'document', selector: { _tag: 'Key', key: 'name', value: 'Plan to "B"' } },
                        { separator: '/', kind: 'page', selector: { _tag: 'Index', index: 0 } },
                    ],
                    end: [
                        { separator: '/', kind: 'document', selector: { _tag: 'Index', index: 0 } },
                        { separator: '/', kind: 'page', selector: { _tag: 'Index', index: -1 } },
                    ],
                }),
            ),
        );
    });

    it.each(['', 'document[0]', '/document[1.5]', '/document[+1]', '/document[@name=Ink]', '/document[@name="Ink"]trailing', '/document[@name="never closed]', '/document[0]/', '(/document[0]/page[0] to )', '( to /document[0]/page[-1])', '(/page[0] to /page[-1]) extra'])(
        'refuses malformed input %s rather than accepting a valid prefix',
        (specifier) => {
            assert.deepStrictEqual(Schema.decodeOption(Specifier.FromString)(specifier), Option.none());
        },
    );

    it.each([
        { text: '/', path: '/', root: true, parent: '/', withoutSelector: '/', isProperty: false, selector: Option.none(), name: Option.none(), leaf: '/' },
        { text: '/document[2]/@color', path: '/document[2]/@color', root: false, parent: '/document[2]', withoutSelector: '/document[2]/@color', isProperty: true, selector: Option.none(), name: Option.none(), leaf: '@color' },
        { text: '/document[@name="Proof"]//page[-2]', path: '/document[@name="Proof"]//page[-2]', root: false, parent: '/document[@name="Proof"]', withoutSelector: '/document[@name="Proof"]//page', isProperty: false, selector: Option.some({ _tag: 'Index', index: -2 }), name: Option.none(), leaf: 'page[-2]' },
        { text: String.raw`/document[@name="\u0041"]`, path: '/document[@name="A"]', root: false, parent: '/', withoutSelector: '/document', isProperty: false, selector: Option.some({ _tag: 'Key', key: 'name', value: 'A' }), name: Option.some('A'), leaf: 'document[@name="A"]' },
        { text: '/page[-0]', path: '/page[0]', root: false, parent: '/', withoutSelector: '/page', isProperty: false, selector: Option.some({ _tag: 'Index', index: 0 }), name: Option.none(), leaf: 'page[0]' },
        { text: '/page[@id=-0]', path: '/page[@id=0]', root: false, parent: '/', withoutSelector: '/page', isProperty: false, selector: Option.some({ _tag: 'Key', key: 'id', value: 0 }), name: Option.none(), leaf: 'page[@id=0]' },
        {
            text: '(/document[0]/page[1] to /document[2]/page[-1])',
            path: '(/document[0]/page[1] to /document[2]/page[-1])',
            root: false,
            parent: '/document[0]',
            withoutSelector: '/document[0]/page',
            isProperty: false,
            selector: Option.some({ _tag: 'Index', index: 1 }),
            name: Option.none(),
            leaf: 'page[1] to page[-1]',
        },
    ])('projects $text into canonical specifier views', ({ text, ...expected }) => {
        const { path, root, selector, parent, withoutSelector, isProperty, name, leaf } = Schema.decodeSync(Specifier.FromString)(text);

        expect({ path, root, selector, parent, withoutSelector, isProperty, name, leaf }).toStrictEqual(expected);
    });
});

describe(Containment, () => {
    it.effect.each([
        { specifier: '/', found: ROOT },
        { specifier: '/document[@name="cover.indd"]/page[-1]', found: PAGES[2] },
        { specifier: '/document[0]/page[-3]', found: PAGES[0] },
        { specifier: '/document[0]/page[2]', found: PAGES[2] },
        { specifier: '/document[0]/page[0]', found: PAGES[0] },
        { specifier: '/document[@name="cover.indd"]/layer[@name="Ink"]', found: INK },
    ])(
        'walks $specifier to the object it names',
        Effect.fnUntraced(function* ({ specifier, found }) {
            assert.strictEqual(yield* walked(specifier), found);
        }),
    );

    it.effect.each([
        { specifier: '/document[@name="back.indd"]', subject: 'document', candidates: ['cover.indd', PROOF.name] },
        { specifier: '/document[0]/page[-4]', subject: 'page among indexes 0 to 2', candidates: [] },
        { specifier: '/document[0]/page[3]', subject: 'page among indexes 0 to 2', candidates: [] },
        { specifier: '/document[1]/page[0]', subject: 'page', candidates: [] },
        { specifier: '/folder[0]', subject: 'folder', candidates: ['document', 'page', 'layer'] },
        { specifier: '(/document[0]/page[0] to /document[0]/page[1])', subject: 'range', candidates: [] },
    ])(
        'answers $specifier, which names no held object, as missing SearchError with its query and candidate names',
        Effect.fnUntraced(function* ({ specifier, subject, candidates }) {
            const refused = yield* Effect.flip(walked(specifier));
            assert.deepStrictEqual([refused._tag, refused.reason._tag, refused.subject, refused.query], ['SearchError', 'Missing', subject, Option.some(specifier)]);
            assert.sameMembers([...refused.candidates], candidates);
        }),
    );

    it.effect.each([
        { held: 'root', object: ROOT, name: Option.none(), specifier: '/' },
        { held: 'document whose name holds quote, range word, and bracket', object: PROOF, name: Option.some(PROOF.name), specifier: String.raw`/document[@name="Plan \"B\" to print]"]` },
        { held: 'named page', object: PAGES[1], name: Option.some('ii'), specifier: '/document[@name="cover.indd"]/page[@name="ii"]' },
        { held: 'page with no key', object: PAGES[2], name: Option.none(), specifier: '/document[@name="cover.indd"]/page[2]' },
        { held: 'layer inside layer', object: INK, name: Option.some('Ink'), specifier: '/document[@name="cover.indd"]/layer[@name="Art"]/layer[@name="Ink"]' },
    ])(
        'names $held by specifier that walks back to it, with its validity and name',
        Effect.fnUntraced(function* ({ object, name, specifier }) {
            const named = yield* Effect.fromOption(HELD.reference(object));
            assert.deepStrictEqual(named, { type: 'Object', valid: true, name, specifier });
            assert.strictEqual(yield* walked(named.specifier), object);
        }),
    );

    it.each([
        { held: 'object whose typename names kind', object: WARM, named: Option.some({ type: 'Tint', specifier: '/tint[@name="Warm"]', valid: true, name: Option.some('Warm') }) },
        { held: 'class instance with no typename, by its constructor name', object: INKED, named: Option.some({ type: 'Swatch', specifier: '/swatch[@name="Ink"]', valid: true, name: Option.some('Ink') }) },
        { held: 'object whose class names no kind', object: { typename: 'Gradient', name: 'Dusk' }, named: Option.none() },
    ])('names $held by kind its class names when that kind states no test of its own', ({ object, named }) => {
        assert.deepStrictEqual(CLASSED.reference(object), named);
    });

    it.effect(
        'finds a keyed item through the lookup its kind states, not by scanning the items',
        Effect.fnUntraced(function* () {
            const looked = new Swatch('Ink');
            const swatch = Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: NAMED, by: { name: (owner, name) => (owner === PALETTE && name === 'Ink' ? looked : undefined) } });
            assert.strictEqual(yield* new Containment(PALETTE, { swatch }).resolve(Specifier.make({ steps: [{ separator: '/', kind: 'swatch', selector: { _tag: 'Key', key: 'name', value: 'Ink' } }] })), looked);
        }),
    );

    it.effect.each([
        { lookup: 'answers nothing', by: () => undefined },
        {
            lookup: 'throws',
            by: () => {
                throw new RangeError('no swatch');
            },
        },
    ])(
        'answers a key whose lookup $lookup as unmatched with the names the items hold, never as the item a scan finds',
        Effect.fnUntraced(function* ({ by }) {
            const swatch = Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: NAMED, by: { name: by } });
            const refused = yield* Effect.flip(new Containment(PALETTE, { swatch }).resolve(Specifier.make({ steps: [{ separator: '/', kind: 'swatch', selector: { _tag: 'Key', key: 'name', value: 'Ink' } }] })));
            assert.deepStrictEqual({ reason: refused.reason._tag, subject: refused.subject, query: refused.query, candidates: refused.candidates }, { reason: 'Missing', subject: 'swatch', query: Option.some('/swatch[@name="Ink"]'), candidates: ['Ink'] });
        }),
    );

    it.effect(
        'uses a declared property accessor instead of the similarly named raw member',
        Effect.fnUntraced(function* () {
            const active = { typename: 'Document', name: 'Art' };
            const inactive = { typename: 'Document', name: 'Proof' };
            const root = { 'active-document': inactive, current: active };
            const containment = new Containment(root, {
                '@active-document': Containment.kind({ property: (owner: typeof root) => owner.current, is: Schema.is(Schema.Struct({ typename: Schema.Literal('Document'), name: Schema.String }))<object> }),
            });
            assert.strictEqual(yield* walked('/@active-document', containment), active);
            assert.deepStrictEqual(containment.reference(active), Option.some({ type: 'Document', name: Option.some('Art'), valid: true, specifier: '/@active-document' }));
        }),
    );

    it.effect.each([
        { specifier: '/metadata', key: 'metadata' },
        { specifier: '/@metadata', key: 'metadata' },
    ])(
        'finds an undeclared selector-less property $specifier on the current owner',
        Effect.fnUntraced(function* ({ specifier, key }) {
            const value = { name: 'Cover' };
            const root = { [key]: value };
            assert.strictEqual(yield* walked(specifier, new Containment(root, {})), value);
        }),
    );

    it.effect(
        'cannot select an index on a declared property',
        Effect.fnUntraced(function* () {
            const root = { active: { name: 'Cover' } };
            const containment = new Containment(root, { '@active': Containment.kind({ property: (owner: typeof root) => owner.active }) });
            const failure = yield* Effect.flip(walked('/@active[0]', containment));
            assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject, candidates: failure.candidates }, { reason: 'Missing', subject: '@active', candidates: [] });
        }),
    );

    it('does not produce a reference for a value whose owner chain loops back on itself', () => {
        const layer = { typename: 'Layer', name: 'Loop' };
        const containment = new Containment({}, { layer: Containment.kind({ items: () => [layer], owner: (value) => value }) });
        assert.deepStrictEqual(containment.reference(layer), Option.none());
    });

    it.effect(
        'terminates nested search through a cyclic collection and returns a missing result',
        Effect.fnUntraced(function* () {
            const root = { name: 'Loop' };
            const containment = new Containment(root, { layer: Containment.kind({ items: (owner: typeof root) => [owner], nested: true, key: NAMED }) });
            const error = yield* Effect.flip(walked('/layer[@name="Ink"]', containment));
            assert.deepStrictEqual({ reason: error.reason._tag, subject: error.subject, candidates: error.candidates }, { reason: 'Missing', subject: 'layer', candidates: ['Loop'] });
        }),
    );

    it.effect(
        'matches object keys through their host string form and generates that same canonical reference',
        Effect.fnUntraced(function* () {
            const swatch = { typename: 'Swatch', id: { toString: () => 'Copper 7' } };
            const root = { swatches: [swatch] };
            const containment = new Containment(root, { swatch: Containment.kind({ items: (owner: typeof root) => owner.swatches, key: Schema.Struct({ id: Schema.Unknown }) }) });
            assert.strictEqual(yield* walked('/swatch[@id="Copper 7"]', containment), swatch);
            assert.deepStrictEqual(containment.reference(swatch), Option.some({ type: 'Swatch', name: Option.none(), valid: true, specifier: '/swatch[@id="Copper 7"]' }));
        }),
    );

    it.effect.each([
        { partition: 'negative length', collection: { length: -1, 0: INKED } },
        { partition: 'fractional length', collection: { length: 1.5, 0: INKED } },
        { partition: 'unsafe length', collection: { length: Number.MAX_SAFE_INTEGER + 1, 0: INKED } },
        { partition: 'absent collection', collection: null },
        {
            partition: 'unreadable item',
            collection: {
                length: 1,
                get 0(): never {
                    throw new Error('not available');
                },
            },
        },
    ])(
        'handles $partition as a missing index',
        Effect.fnUntraced(function* ({ collection }) {
            const containment = new Containment({}, { swatch: Containment.kind({ items: () => collection }) });
            const failure = yield* Effect.flip(walked('/swatch[0]', containment));
            assert.deepStrictEqual({ reason: failure.reason._tag, query: failure.query, candidates: failure.candidates }, { reason: 'Missing', query: Option.some('/swatch[0]'), candidates: [] });
        }),
    );

    it.effect.each([
        {
            partition: 'collection callback',
            path: '/swatch[0]',
            containment: new Containment(
                {},
                {
                    swatch: Containment.kind({
                        items: () => {
                            throw new Error('host unavailable');
                        },
                    }),
                },
            ),
            subject: 'swatch',
        },
        {
            partition: 'property callback',
            path: '/@swatch',
            containment: new Containment(
                {},
                {
                    '@swatch': Containment.kind({
                        property: () => {
                            throw new Error('host unavailable');
                        },
                    }),
                },
            ),
            subject: '@swatch',
        },
        {
            partition: 'raw property getter',
            path: '/@swatch',
            containment: new Containment(
                {
                    get swatch(): never {
                        throw new Error('host unavailable');
                    },
                },
                {},
            ),
            subject: '@swatch',
        },
    ])(
        'converts a throwing $partition into missing search result',
        Effect.fnUntraced(function* ({ containment, path, subject }) {
            const failure = yield* Effect.flip(walked(path, containment));
            assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject, query: failure.query }, { reason: 'Missing', subject, query: Option.some(path) });
        }),
    );

    it.each([
        {
            partition: 'kind predicate',
            kind: Containment.kind({
                items: () => [INKED],
                is: (_value): _value is Swatch => {
                    throw new Error('host unavailable');
                },
            }),
        },
        {
            partition: 'owner callback',
            kind: Containment.kind({
                items: () => [INKED],
                owner: () => {
                    throw new Error('host unavailable');
                },
            }),
        },
    ])('does not name a reference when the $partition throws', ({ kind }) => {
        assert.deepStrictEqual(new Containment({}, { swatch: kind }).reference(INKED), Option.none());
    });

    it.effect(
        'ignores an unreadable key in candidates and can address its item by index',
        Effect.fnUntraced(function* () {
            const unreadable = {
                typename: 'Swatch',
                id: {
                    toString(): never {
                        throw new Error('host unavailable');
                    },
                },
            };
            const visible = { typename: 'Swatch', id: { toString: () => 'Ink' } };
            const containment = new Containment({}, { swatch: Containment.kind({ items: () => [unreadable, visible], key: Schema.Struct({ id: Schema.Unknown }) }) });
            const failure = yield* Effect.flip(walked('/swatch[@id="Missing"]', containment));
            assert.deepStrictEqual({ reason: failure.reason._tag, candidates: failure.candidates }, { reason: 'Missing', candidates: ['Ink'] });
            assert.deepStrictEqual(containment.reference(unreadable), Option.some({ type: 'Swatch', name: Option.none(), valid: true, specifier: '/swatch[0]' }));
        }),
    );
});
