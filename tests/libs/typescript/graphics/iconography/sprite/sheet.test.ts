import { assert, describe, it } from '@effect/vitest';
import { IconFamily } from '@rasm/iconography/family';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSheet } from '@rasm/iconography/sprite/sheet';
import { Array, Effect, Option, Record, Struct } from 'effect';
import { Xml } from 'effect/encoding';

// --- [OPERATIONS] ----------------------------------------------------------------------

const icons = Record.map((svg: string) => Effect.map(Master.parse(svg), (master) => IconFamily.of(master)));

const drawn = Effect.fnUntraced(function* (drawings: Record.ReadonlyRecord<string, string>, options?: Parameters<typeof SpriteSheet.build>[1]) {
    const sheet = yield* SpriteSheet.build(yield* Effect.all(icons(drawings)), options);
    return { ...sheet, elements: Master.descendants(yield* Xml.parse(sheet.svg, { namespaces: 'strict' }).pipe(Effect.fromResult, Effect.orDie)) };
});

const attributesOf = (elements: readonly Xml.Element[], name: string) => elements.filter(({ localName }) => localName === name).map(Struct.get('attributes'));

const idsOf = (elements: readonly Xml.Element[]) => elements.flatMap(({ attributes }) => Option.toArray(Record.get(attributes, 'id')));

// --- [FIXTURES] ------------------------------------------------------------------------

const RED = String.raw`<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="48" viewBox="0 0 24 24" overflow="visible"><defs><linearGradient id="g"><stop stop-color="red"/></linearGradient></defs><title id="label">Red</title><desc id="details">Details</desc><rect aria-labelledby="label details" fill="url( '#\67' ) red"/><use xlink:href="#g"/></svg>`;
const BLUE = '<svg:svg xmlns:svg="http://www.w3.org/2000/svg" viewBox="0 0 20 20"><svg:defs><svg:linearGradient id="g"><svg:stop stop-color="blue"/></svg:linearGradient></svg:defs><svg:rect fill="url(#g)"/></svg:svg>';
const COLORS = drawn({ red: RED, blue: BLUE }, { prefix: 'ic-' });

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
            const named = [...attributesOf(elements, 'title'), ...attributesOf(elements, 'desc')].map(({ id }) => id).join(' ');
            assert.deepStrictEqual(
                attributesOf(elements, 'rect').flatMap((attributes) => Option.toArray(Record.get(attributes, 'aria-labelledby'))),
                [named],
            );
        }),
    );

    it.effect(
        'shares no id between two sheets of one page, icons of like names included',
        Effect.fnUntraced(function* () {
            const sheets = yield* Effect.forEach(['a-', 'a_', 'a.'], (prefix) => drawn({ mark: BLUE }, { prefix }));
            const ids = sheets.flatMap(({ elements }) => idsOf(elements));
            assert.deepStrictEqual([ids.length, new Set(ids).size], [6, 6]);
        }),
    );

    it.effect(
        'follows animation timing to its renamed element through escapes, clock values kept',
        Effect.fnUntraced(function* () {
            const { elements } = yield* drawn({ mark: String.raw`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect id="anim;2.part"><animate attributeName="opacity" begin="anim\;2\.part.click+0.1s; 3.5s; indefinite" end="anim\;2\.part.end"/></rect></svg>` });
            const [source] = attributesOf(elements, 'rect').map(({ id = '' }) => id.replaceAll(/[.;]/gv, String.raw`\$&`));
            assert.deepStrictEqual(attributesOf(elements, 'animate'), [{ attributeName: 'opacity', begin: `${source}.click+0.1s; 3.5s; indefinite`, end: `${source}.end` }]);
        }),
    );

    it.effect(
        'keeps the namespaces of each icon, one prefix bound to two of them included',
        Effect.fnUntraced(function* () {
            const { elements } = yield* drawn(Record.map({ first: 'urn:alpha', second: 'urn:beta' }, (uri) => `<svg xmlns="http://www.w3.org/2000/svg" xmlns:ext="${uri}" viewBox="0 0 16 16"><ext:note/></svg>`));
            assert.deepStrictEqual(
                elements.filter(({ localName }) => localName === 'note').map(({ namespace }) => namespace),
                ['urn:alpha', 'urn:beta'],
            );
        }),
    );

    it.effect(
        'references a symbol in the page, or in the file its sheet is served from',
        Effect.fnUntraced(function* () {
            const [inline, served] = yield* Effect.all([drawn({ mark: BLUE }), drawn({ mark: BLUE }, { url: '/icons.svg' })]);
            assert.deepStrictEqual([inline.symbols['mark']?.href, served.symbols['mark']?.href], ['#mark', '/icons.svg#mark']);
        }),
    );

    it.effect.each([
        { fault: 'a prefix no id starts with', name: 'ok', prefix: '1bad' },
        { fault: 'a name of two words', name: 'bad name', prefix: '' },
    ])(
        'refuses $fault',
        Effect.fnUntraced(function* ({ name, prefix }) {
            assert.deepStrictEqual((yield* Effect.flip(drawn({ [name]: BLUE }, { prefix }))).reason, { _tag: 'Attribute', name: 'id', value: `${prefix}${name}` });
        }),
    );
});
