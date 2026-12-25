import { assert, describe, it } from '@effect/vitest';
import { IconFamily } from '@rasm/iconography/family';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSheet } from '@rasm/iconography/sprite/sheet';
import { Array, Effect, Option, Predicate, Record, Result, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [OPERATIONS] ----------------------------------------------------------------------

const descendants = (element: Xml.Element): readonly Xml.Element[] => [element, ...element.children.flatMap((child) => (Predicate.isString(child) ? [] : descendants(child)))];

const createSheet = Effect.fnUntraced(function* (drawings: Record.ReadonlyRecord<string, string>, options?: Parameters<typeof SpriteSheet.create>[1]) {
    const icons = yield* Effect.all(Record.map(drawings, (svg) => Effect.fromResult(IconFamily.parse(svg))));
    const sheet = yield* SpriteSheet.create(icons, options);
    return { ...sheet, elements: descendants(Result.getOrThrow(Xml.parse(sheet.svg, { namespaces: 'strict' }))) };
});

const attributesOf = (elements: readonly Xml.Element[], name: string) => elements.filter(({ localName }) => localName === name).map(Struct.get('attributes'));

const idsOf = (elements: readonly Xml.Element[]) => elements.flatMap(({ attributes }) => Option.toArray(Record.get(attributes, 'id')));

// --- [FIXTURES] ------------------------------------------------------------------------

const RED = String.raw`<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="48" viewBox="0 0 24 24" overflow="visible"><defs><linearGradient id="g"><stop stop-color="red"/></linearGradient></defs><title id="label">Red</title><desc id="details">Details</desc><rect aria-labelledby="label details" fill="url( '#\67' ) red"/><use xlink:href="#g"/></svg>`;
const BLUE = '<svg:svg xmlns:svg="http://www.w3.org/2000/svg" viewBox="0 0 20 20"><svg:defs><svg:linearGradient id="g"><svg:stop stop-color="blue"/></svg:linearGradient></svg:defs><svg:rect fill="url(#g)"/></svg:svg>';
const COLORS = createSheet({ red: RED, blue: BLUE }, { prefix: 'ic-' });

// --- [TESTS] ---------------------------------------------------------------------------

describe(SpriteSheet, () => {
    it.effect(
        'holds each icon as a symbol of its viewBox and inherited presentation, its own size left out',
        Effect.fnUntraced(function* () {
            const symbols = attributesOf((yield* COLORS).elements, 'symbol').map(Record.filter((_, name) => ['id', 'viewBox', 'overflow', 'width'].includes(name)));
            assert.deepStrictEqual(symbols, [
                { id: 'ic-blue', viewBox: '0 0 20 20' },
                { id: 'ic-red', viewBox: '0 0 24 24', overflow: 'visible' },
            ]);
        }),
    );

    it.effect(
        'keeps definitions of one id apart, each reference following its own icon',
        Effect.fnUntraced(function* () {
            const { elements } = yield* COLORS;
            const [blue, red] = attributesOf(elements, 'linearGradient').map(({ id }) => id);
            assert.deepStrictEqual(Array.dedupe(idsOf(elements)), idsOf(elements));
            assert.deepStrictEqual(
                attributesOf(elements, 'rect').map(({ fill = '' }) => fill.replace(')red', ') red')),
                [`url(#${blue})`, `url(#${red}) red`],
            );
            assert.deepStrictEqual(attributesOf(elements, 'use'), [{ 'xlink:href': `#${red}` }]);
        }),
    );

    it.effect(
        'keeps a label naming every element it named',
        Effect.fnUntraced(function* () {
            const { elements } = yield* COLORS;
            const labels = [...attributesOf(elements, 'title'), ...attributesOf(elements, 'desc')].map(({ id }) => id).join(' ');
            assert.deepStrictEqual(
                attributesOf(elements, 'rect').flatMap((attributes) => Option.toArray(Record.get(attributes, 'aria-labelledby'))),
                [labels],
            );
        }),
    );

    it.effect(
        'shares no id between two sheets of one page, icons of like names included',
        Effect.fnUntraced(function* () {
            const sheets = yield* Effect.forEach(['a-', 'a_', 'a.'], (prefix) => createSheet({ mark: BLUE }, { prefix }));
            const ids = sheets.flatMap(({ elements }) => idsOf(elements));
            assert.deepStrictEqual([ids.length, new Set(ids).size], [6, 6]);
        }),
    );

    it.effect(
        'follows animation timing to its renamed element through escapes, clock values kept',
        Effect.fnUntraced(function* () {
            const { elements } = yield* createSheet({ mark: String.raw`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect id="anim;2.part"><animate attributeName="opacity" begin="anim\;2\.part.click+0.1s; 3.5s; indefinite" end="anim\;2\.part.end"/></rect></svg>` });
            const [source] = attributesOf(elements, 'rect').map(({ id = '' }) => id.replaceAll(/[.;]/gv, String.raw`\$&`));
            assert.deepStrictEqual(attributesOf(elements, 'animate'), [{ attributeName: 'opacity', begin: `${source}.click+0.1s; 3.5s; indefinite`, end: `${source}.end` }]);
        }),
    );

    it.effect(
        'keeps the namespaces of each icon, one prefix bound to two of them included',
        Effect.fnUntraced(function* () {
            const { elements } = yield* createSheet(Record.map({ first: 'urn:alpha', second: 'urn:beta' }, (uri) => `<svg xmlns="http://www.w3.org/2000/svg" xmlns:ext="${uri}" viewBox="0 0 16 16"><ext:note/></svg>`));
            assert.deepStrictEqual(
                elements.filter(({ localName }) => localName === 'note').map(({ namespace }) => namespace),
                ['urn:alpha', 'urn:beta'],
            );
        }),
    );

    it.effect(
        'references a symbol in the page, or in the file its sheet is served from',
        Effect.fnUntraced(function* () {
            const [inline, external] = yield* Effect.all([createSheet({ mark: BLUE }), createSheet({ mark: BLUE }, { url: '/icons.svg' })]);
            assert.deepStrictEqual([inline.symbols['mark']?.href, external.symbols['mark']?.href], ['#mark', '/icons.svg#mark']);
        }),
    );

    it.effect(
        'leaves out what runs a script, and keeps attributes a rule selects by',
        Effect.fnUntraced(function* () {
            const { elements } = yield* createSheet({ mark: '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" onclick="boom()" data-state="on"><script>boom()</script><a href="javascript:boom()"><rect onload="boom()" data-part="lid"/></a></svg>' });
            const contents = elements.filter(({ localName }) => localName !== 'svg').map(({ localName, attributes }) => ({ localName, attributes: Struct.omit(attributes, ['id', 'viewBox']) }));
            assert.deepStrictEqual(contents, [
                { localName: 'symbol', attributes: { 'data-state': 'on' } },
                { localName: 'a', attributes: {} },
                { localName: 'rect', attributes: { 'data-part': 'lid' } },
            ]);
        }),
    );

    it.effect(
        'draws each icon from the optical size its width asks for, the largest without one',
        Effect.fnUntraced(function* () {
            const parseSquare = (side: number) => Master.parse(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${side} ${side}"/>`);
            const mark = yield* Effect.fromResult(Result.map(Result.all([parseSquare(16), parseSquare(24)]), ([small, large]) => IconFamily.of(small, large)));
            const [small, largest] = yield* Effect.all([SpriteSheet.create({ mark }, { targetWidth: 16 }), SpriteSheet.create({ mark })]);
            assert.deepStrictEqual(
                [small, largest].map(({ symbols }) => symbols['mark']?.viewBox),
                [
                    [0, 0, 16, 16],
                    [0, 0, 24, 24],
                ],
            );
        }),
    );

    it.effect(
        'refuses a sheet of no icons',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual((yield* Effect.flip(createSheet({}))).reason, { _tag: 'Missing', names: ['symbol'] });
        }),
    );

    it.effect.each([
        { fault: 'a prefix no id starts with', name: 'ok', prefix: '1bad' },
        { fault: 'a name of two words', name: 'bad name', prefix: '' },
    ])(
        'refuses $fault',
        Effect.fnUntraced(function* ({ name, prefix }) {
            assert.deepStrictEqual((yield* Effect.flip(createSheet({ [name]: BLUE }, { prefix }))).reason, { _tag: 'Attribute', name: 'id', value: `${prefix}${name}` });
        }),
    );
});
