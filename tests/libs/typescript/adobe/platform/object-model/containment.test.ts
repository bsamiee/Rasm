import { assert, describe, it } from '@effect/vitest';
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

const Kind = Schema.String.check(Schema.isPattern(/^@?[A-Za-z][\w-]*$/u));
const Step = Schema.Struct({
    separator: Schema.Literals(['/', '//']),
    kind: Kind,
    selector: Schema.optionalKey(Schema.Union([Schema.TaggedStruct('Index', { index: Schema.Int }), Schema.TaggedStruct('Key', { key: Kind.check(Schema.isPattern(/^[A-Za-z]/u)), value: Schema.Union([Schema.Int, Schema.String, Schema.Literals(HOSTILE)]) })])),
});
const Path = Schema.Union([Schema.Struct({ steps: Schema.Array(Step) }), Schema.Struct({ steps: Schema.NonEmptyArray(Step), end: Schema.NonEmptyArray(Step) })]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const walked = (specifier: string) => Effect.orDie(Schema.decodeEffect(Specifier.FromString)(specifier)).pipe(Effect.flatMap((parsed) => HELD.resolve(parsed)));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('object specifier', () => {
    it.prop('reads back every path it writes, quotes, backslashes, escape-like text, and ranges included', { path: Path }, ({ path }) => {
        const made = Specifier.make(path);
        assert.deepStrictEqual(Schema.decodeOption(Specifier.FromString)(made.path), Option.some(made));
    });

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

    it.each([
        { side: 'an empty end', specifier: '(/document[0]/page[0] to )' },
        { side: 'an empty start', specifier: '( to /document[0]/page[-1])' },
    ])('refuses $specifier, a range with $side', ({ specifier }) => {
        assert.deepStrictEqual(Schema.decodeOption(Specifier.FromString)(specifier), Option.none());
    });

    it.effect.each([
        { specifier: '/document[@name="cover.indd"]/page[-1]', found: PAGES[2] },
        { specifier: '/document[0]/page[0]', found: PAGES[0] },
        { specifier: '/document[@name="cover.indd"]/layer[@name="Ink"]', found: INK },
    ])(
        'walks $specifier to the object it names',
        Effect.fnUntraced(function* ({ specifier, found }) {
            assert.strictEqual(yield* walked(specifier), found);
        }),
    );

    it.effect.each([
        { specifier: '/document[@name="back.indd"]', candidates: ['cover.indd', PROOF.name] },
        { specifier: '/document[0]/page[-4]', candidates: [] },
        { specifier: '/folder[0]', candidates: ['document', 'page', 'layer'] },
    ])(
        'answers $specifier, which names no held object, as unmatched with its query and the names it could have taken',
        Effect.fnUntraced(function* ({ specifier, candidates }) {
            const refused = yield* Effect.flip(walked(specifier));
            assert.strictEqual(refused._tag, 'Unmatched');
            assert.deepStrictEqual(refused.query, Option.some(specifier));
            assert.sameMembers([...refused.candidates], candidates);
        }),
    );

    it.effect.each([
        { held: 'a document whose name holds a quote, a range word, and a bracket', object: PROOF, name: Option.some(PROOF.name) },
        { held: 'a named page', object: PAGES[1], name: Option.some('ii') },
        { held: 'a page with no key', object: PAGES[2], name: Option.none() },
        { held: 'a layer inside a layer', object: INK, name: Option.some('Ink') },
    ])(
        'names $held by a specifier that walks back to it, with its validity and name',
        Effect.fnUntraced(function* ({ object, name }) {
            const named = yield* Effect.fromOption(HELD.reference(object));
            assert.deepStrictEqual([named.valid, named.name], [true, name]);
            assert.strictEqual(yield* walked(named.specifier), object);
        }),
    );

    it.each([
        { held: 'an object whose typename names the kind', object: WARM, named: Option.some(Specifier.Reference.make({ type: 'Tint', specifier: '/tint[@name="Warm"]', valid: true, name: Option.some('Warm') })) },
        { held: 'a class instance with no typename, by its constructor name', object: INKED, named: Option.some(Specifier.Reference.make({ type: 'Swatch', specifier: '/swatch[@name="Ink"]', valid: true, name: Option.some('Ink') })) },
        { held: 'an object whose class names no kind', object: { typename: 'Gradient', name: 'Dusk' }, named: Option.none() },
    ])('names $held by the kind its class names when that kind states no test of its own', ({ object, named }) => {
        assert.deepStrictEqual(CLASSED.reference(object), named);
    });

    it.effect(
        'accepts a kind key naming members its items hold and refuses one naming a member they lack or another type',
        Effect.fnUntraced(function* () {
            const swatch = Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: NAMED });
            // @ts-expect-error a swatch holds no tint member
            Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: Schema.Struct({ tint: Schema.String }) });
            // @ts-expect-error a swatch name is text, not a number
            Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: Schema.Struct({ name: Schema.Int }) });
            // @ts-expect-error a lookup answers a key field the kind states
            Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: NAMED, by: { tint: () => INKED } });
            assert.strictEqual(yield* new Containment(PALETTE, { swatch }).resolve(Specifier.make({ steps: [{ separator: '/', kind: 'swatch', selector: { _tag: 'Key', key: 'name', value: 'Ink' } }] })), INKED);
        }),
    );

    it.effect(
        'finds a keyed item through the lookup its kind states, not by scanning the items',
        Effect.fnUntraced(function* () {
            const looked = new Swatch('Ink');
            const swatch = Containment.kind({ items: ({ swatches }: typeof PALETTE) => swatches, key: NAMED, by: { name: () => looked } });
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
            assert.deepStrictEqual(refused.candidates, ['Ink']);
        }),
    );
});
