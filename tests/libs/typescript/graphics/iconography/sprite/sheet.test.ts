import { assert, layer } from '@effect/vitest';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSheet } from '@rasm/iconography/sprite/sheet';
import { Array, Effect, Layer, Option, Path, Predicate, Record, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import type { Xml } from 'effect/encoding';
import { type ChildNode, parse } from 'postcss';

// --- [OPERATIONS] ----------------------------------------------------------------------

const elementsOf = ({ svg }: SpriteSheet) => Effect.map(Master.parseSvgRoot(svg, 'sprite'), Master.descendants);

const attributesOf = (elements: readonly Xml.Element[], name: string) => elements.filter(({ localName }) => localName === name).map(Struct.get('attributes'));

const statements = (nodes: readonly ChildNode[]): readonly ChildNode[] => nodes.flatMap((node) => [node, ...('nodes' in node ? statements(node.nodes ?? []) : [])]);

// --- [FIXTURES] ------------------------------------------------------------------------

const SQUARE = Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16"/></svg>');
const COLORS = Effect.all({
    red: Master.parse(
        String.raw`<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 24 24" overflow="visible"><defs><linearGradient id="g"><stop stop-color="red"/></linearGradient></defs><title id="label">Red</title><desc id="details">Details</desc><rect aria-labelledby="label details" fill="url( '#\67' ) red"/><use xlink:href="#g"/></svg>`,
    ),
    blue: Master.parse('<svg:svg xmlns:svg="http://www.w3.org/2000/svg" viewBox="0 0 20 20"><svg:defs><svg:linearGradient id="g"><svg:stop stop-color="blue"/></svg:linearGradient></svg:defs><svg:rect fill="url(#g)"/></svg:svg>'),
}).pipe(Effect.flatMap((masters) => SpriteSheet.build(masters, { prefix: 'ic-' })));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(Path.layer, Digest.layerWebCrypto))('SpriteSheet', (it) => {
    it.effect(
        'holds each icon as a symbol of its viewBox and inherited presentation',
        Effect.fnUntraced(function* () {
            const symbols = attributesOf(yield* elementsOf(yield* COLORS), 'symbol');
            assert.deepStrictEqual(symbols, [
                { id: 'ic-blue', viewBox: '0 0 20 20' },
                { id: 'ic-red', viewBox: '0 0 24 24', overflow: 'visible' },
            ]);
        }),
    );

    it.effect(
        'keeps definitions of one id apart, each reference following its own icon',
        Effect.fnUntraced(function* () {
            const elements = yield* elementsOf(yield* COLORS);
            const ids = elements.flatMap(({ attributes }) => Option.toArray(Option.fromUndefinedOr(attributes['id'])));
            const [blue, red] = attributesOf(elements, 'linearGradient').map(({ id }) => id);
            assert.deepStrictEqual(Array.dedupe(ids), ids);
            assert.deepStrictEqual(attributesOf(elements, 'stop'), [{ 'stop-color': 'blue' }, { 'stop-color': 'red' }]);
            assert.deepStrictEqual(
                attributesOf(elements, 'rect').map(({ fill }) => fill),
                [`url(#${blue})`, `url(#${red}) red`],
            );
            assert.deepStrictEqual(attributesOf(elements, 'use'), [{ 'xlink:href': `#${red}` }]);
        }),
    );

    it.effect(
        'keeps a label naming every element it named',
        Effect.fnUntraced(function* () {
            const elements = yield* elementsOf(yield* COLORS);
            const named = [...attributesOf(elements, 'title'), ...attributesOf(elements, 'desc')].map(({ id }) => id).join(' ');
            assert.include(
                attributesOf(elements, 'rect').map((attributes) => attributes['aria-labelledby']),
                named,
            );
        }),
    );

    it.effect(
        'follows animation timing to its renamed element through escapes, clock values kept',
        Effect.fnUntraced(function* () {
            const mark = yield* Master.parse(String.raw`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect id="anim;2.part"><animate attributeName="opacity" begin="anim\;2\.part.click+0.1s; 3.5s; indefinite" end="anim\;2\.part.end"/></rect></svg>`);
            const elements = yield* elementsOf(yield* SpriteSheet.build({ mark }));
            const [source] = attributesOf(elements, 'rect').map(({ id = '' }) => id.replaceAll(/[.;]/gv, String.raw`\$&`));
            assert.deepStrictEqual(attributesOf(elements, 'animate'), [{ attributeName: 'opacity', begin: `${source}.click+0.1s; 3.5s; indefinite`, end: `${source}.end` }]);
        }),
    );

    it.effect(
        'scopes each style rule to its symbol, its hoisted definitions, or both',
        Effect.fnUntraced(function* () {
            const styled = yield* Master.parse(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" id="root"><style>svg{opacity:0.9}#root #g{color:red}defs .tone{stop-color:red}.tone{stop-opacity:0.5}@keyframes pulse{to{opacity:1}}.accent{animation:pulse 1s}</style><defs><linearGradient id="g"><stop class="tone"/></linearGradient></defs><rect class="accent" fill="url(#g)"/></svg>',
            );
            const elements = yield* elementsOf(yield* SpriteSheet.build({ 'v1.2': styled }, { prefix: 'ic-' }));
            const css = statements(
                parse(
                    elements
                        .filter(({ localName }) => localName === 'style')
                        .flatMap(({ children }) => children.filter(Predicate.isString))
                        .join(''),
                ).nodes,
            );
            const [definitions] = attributesOf(elements, 'g').map(({ id }) => id);
            const [gradient] = attributesOf(elements, 'linearGradient').map(({ id }) => id);
            const [pulse] = css.filter((node) => node.type === 'atrule').map(({ params }) => params);
            assert.deepStrictEqual(
                css.filter((node) => node.type === 'rule').map(({ selectors, nodes }) => [new Set(selectors), nodes.join('')]),
                [
                    [new Set([String.raw`#ic-v1\.2`]), 'opacity:0.9'],
                    [new Set([`#${gradient}`]), 'color:red'],
                    [new Set([`#${definitions} .tone`]), 'stop-color:red'],
                    [new Set([String.raw`#ic-v1\.2 .tone`, `#${definitions} .tone`]), 'stop-opacity:0.5'],
                    [new Set(['to']), 'opacity:1'],
                    [new Set([String.raw`#ic-v1\.2 .accent`]), `animation:${pulse} 1s`],
                ],
            );
            assert.notStrictEqual(pulse, 'pulse');
        }),
    );

    it.effect(
        'renames definitions past a symbol of the name they would take',
        Effect.fnUntraced(function* () {
            const gradient = yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><defs><linearGradient id="g"/></defs><rect fill="url(#g)"/></svg>');
            const plain = yield* SpriteSheet.build({ mark: gradient });
            const taken = Option.getOrThrow(Array.findFirst(attributesOf(yield* elementsOf(plain), 'linearGradient'), ({ id }) => Option.fromUndefinedOr(id)));
            const recolored = yield* elementsOf(yield* SpriteSheet.build({ [taken]: gradient }));
            const renamed = Option.getOrThrow(Array.findFirst(attributesOf(recolored, 'linearGradient'), ({ id }) => Option.fromUndefinedOr(id)));
            assert.notStrictEqual(renamed, taken);
            assert.deepStrictEqual(attributesOf(recolored, 'rect'), [{ fill: `url(#${renamed})` }]);
        }),
    );

    it.effect(
        'refuses icons that bind one prefix to two namespaces',
        Effect.fnUntraced(function* () {
            const [first, second] = yield* Effect.all([Master.parse('<svg xmlns="http://www.w3.org/2000/svg" xmlns:ext="urn:alpha" viewBox="0 0 16 16"/>'), Master.parse('<svg xmlns="http://www.w3.org/2000/svg" xmlns:ext="urn:beta" viewBox="0 0 16 16"/>')]);
            assert.deepStrictEqual((yield* Effect.flip(SpriteSheet.build({ first, second }))).reason, { _tag: 'Conflict', key: 'xmlns:ext' });
        }),
    );

    it.effect.each([
        { fault: 'no icons', names: [], prefix: '', reason: { _tag: 'Missing', names: ['symbol'] } },
        { fault: 'a prefix no id starts with', names: ['ok'], prefix: '1bad', reason: { _tag: 'Attribute', name: 'id', value: '1bad' } },
        { fault: 'a name of two words', names: ['bad name'], prefix: '', reason: { _tag: 'Attribute', name: 'id', value: 'bad name' } },
    ] as const)(
        'refuses $fault',
        Effect.fnUntraced(function* ({ names, prefix, reason }) {
            const square = yield* SQUARE;
            assert.deepStrictEqual(
                (yield* Effect.flip(
                    SpriteSheet.build(
                        Record.fromIterableWith(names, (name) => [name, square]),
                        { prefix },
                    ),
                )).reason,
                reason,
            );
        }),
    );
});
