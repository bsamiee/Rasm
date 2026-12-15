import { assert, it } from '@effect/vitest';
import { Master } from '@rasm/iconography/source/master';
import { SpriteSheet } from '@rasm/iconography/sprite/sheet';
import { Effect, Layer, Option, Path, Predicate } from 'effect';
import { Digest } from 'effect/crypto';
import { type ChildNode, parse } from 'postcss';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BASE_LAYER = Layer.merge(Path.layer, Digest.layerWebCrypto);

// --- [OPERATIONS] ----------------------------------------------------------------------

const flattenNodes = (nodes: readonly ChildNode[]): readonly ChildNode[] => nodes.flatMap((node) => (node.type === 'rule' || node.type === 'atrule' ? [node, ...flattenNodes(node.nodes ?? [])] : [node]));

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(BASE_LAYER)('SpriteSheet', (suite) => {
    suite.effect('hoists independent definitions and rewrites each symbol’s local references without collisions', () =>
        Effect.gen(function* () {
            const [red, blue] = yield* Effect.all([
                Master.parse(
                    String.raw`<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 24 24" overflow="visible"><defs><linearGradient id="g"><stop stop-color="red"/></linearGradient></defs><title id="label">Red</title><desc id="details">Details</desc><rect width="24" height="24" aria-labelledby="label details" fill="url( '#\67' ) red"/><use xlink:href="#g"/></svg>`,
                ),
                Master.parse('<svg:svg xmlns:svg="http://www.w3.org/2000/svg" viewBox="0 0 20 20"><svg:defs><svg:linearGradient id="g"><svg:stop stop-color="blue"/></svg:linearGradient></svg:defs><svg:rect width="20" height="20" fill="url(#g)"/></svg:svg>'),
            ]);
            const sprite = yield* SpriteSheet.build({ red, blue }, { prefix: 'ic-' });
            const root = yield* Master.parseSvgRoot(sprite.svg, 'sprite');
            const nodes = Master.descendants(root);
            const defs = Option.getOrThrow(Option.fromUndefinedOr(nodes.find(({ localName }) => localName === 'defs')));
            const gradients = Master.descendants(defs).filter(({ localName }) => localName === 'linearGradient');
            const redGradient = Option.getOrThrow(Option.fromUndefinedOr(gradients.find((gradient) => Master.descendants(gradient).some(({ attributes }) => attributes['stop-color'] === 'red'))));
            const blueGradient = Option.getOrThrow(Option.fromUndefinedOr(gradients.find((gradient) => Master.descendants(gradient).some(({ attributes }) => attributes['stop-color'] === 'blue'))));
            const symRed = Option.getOrThrow(Option.fromUndefinedOr(nodes.find(({ localName, attributes }) => localName === 'symbol' && attributes['id'] === 'ic-red')));
            const symBlue = Option.getOrThrow(Option.fromUndefinedOr(nodes.find(({ localName, attributes }) => localName === 'symbol' && attributes['id'] === 'ic-blue')));
            const redNodes = Master.descendants(symRed);
            const blueNodes = Master.descendants(symBlue);
            const redRect = Option.getOrThrow(Option.fromUndefinedOr(redNodes.find(({ localName }) => localName === 'rect')));
            const blueRect = Option.getOrThrow(Option.fromUndefinedOr(blueNodes.find(({ localName }) => localName === 'rect')));
            const allIds = nodes.flatMap(({ attributes }) => Option.toArray(Option.fromUndefinedOr(attributes['id'])));
            assert.strictEqual(new Set(allIds).size, allIds.length);
            assert.isTrue(root.children.includes(defs));
            assert.strictEqual(symRed.attributes['overflow'], 'visible');
            assert.deepStrictEqual([symRed.attributes['viewBox'], symBlue.attributes['viewBox']], ['0 0 24 24', '0 0 20 20']);
            assert.strictEqual(redRect.attributes['fill'], `url(#${redGradient.attributes['id']}) red`);
            assert.strictEqual(blueRect.attributes['fill'], `url(#${blueGradient.attributes['id']})`);
            assert.strictEqual(blueRect.name, 'rect');
            assert.deepStrictEqual(
                redRect.attributes['aria-labelledby']?.split(' '),
                redNodes.filter(({ localName }) => localName === 'title' || localName === 'desc').map(({ attributes }) => attributes['id']),
            );
            assert.strictEqual(redNodes.find(({ localName }) => localName === 'use')?.attributes['xlink:href'], `#${redGradient.attributes['id']}`);
        }),
    );

    suite.effect('rewrites animation timing references in a semicolon-separated list while preserving numerical offsets', () =>
        Effect.gen(function* () {
            const master = yield* Master.parse(String.raw`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect id="anim;2.part" width="16" height="16"><animate attributeName="opacity" begin="anim\;2\.part.click+0.1s; 3.5s; indefinite" end="anim\;2\.part.end"/></rect></svg>`);
            const sprite = yield* SpriteSheet.build({ mark: master });
            const nodes = Master.descendants(yield* Master.parseSvgRoot(sprite.svg, 'sprite'));
            const rect = Option.getOrThrow(Option.fromUndefinedOr(nodes.find(({ localName }) => localName === 'rect')));
            const animation = Option.getOrThrow(Option.fromUndefinedOr(nodes.find(({ localName }) => localName === 'animate')));
            const id = Option.getOrThrow(Option.fromUndefinedOr(rect.attributes['id']));
            assert.match(id, /^.+anim;2\.part$/v);
            const eventSource = String.raw`${id.slice(0, -'anim;2.part'.length)}anim\;2\.part`;
            assert.strictEqual(animation.attributes['begin'], `${eventSource}.click+0.1s; 3.5s; indefinite`);
            assert.strictEqual(animation.attributes['end'], `${eventSource}.end`);
        }),
    );

    suite.effect('scopes style rules on symbols and hoisted definitions and keeps keyframe names linked to animations', () =>
        Effect.gen(function* () {
            const master = yield* Master.parse(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" id="root"><style>svg { opacity: 0.9; } #root #g { color: red; } defs .tone { stop-color: red; } .tone { stop-opacity: 0.5; } @keyframes pulse { from { opacity: 0; } to { opacity: 1; } } .accent { animation: pulse 1s; }</style><defs><linearGradient id="g"><stop class="tone"/></linearGradient></defs><rect class="accent" fill="url(#g)" width="16" height="16"/></svg>',
            );
            const sprite = yield* SpriteSheet.build({ 'v1.2': master }, { prefix: 'ic-' });
            const nodes = Master.descendants(yield* Master.parseSvgRoot(sprite.svg, 'sprite'));
            const css = nodes
                .filter(({ localName }) => localName === 'style')
                .flatMap(({ children }) => children.filter(Predicate.isString))
                .join('\n');
            const cssNodes = flattenNodes(parse(css).nodes);
            const declRule = (property: string) => cssNodes.flatMap((node) => (node.type === 'rule' && node.nodes.some((child) => child.type === 'decl' && child.prop === property) ? [node.selector] : []));
            const group = Option.getOrThrow(Option.fromUndefinedOr(nodes.find(({ localName }) => localName === 'g')));
            const groupId = Option.getOrThrow(Option.fromUndefinedOr(group.attributes['id']));
            assert.isTrue(Master.descendants(group).some(({ localName }) => localName === 'linearGradient'));
            const gradientId = Option.getOrThrow(Option.fromUndefinedOr(nodes.find(({ localName }) => localName === 'linearGradient')?.attributes['id']));
            assert.deepStrictEqual(declRule('color'), [`#${gradientId}`]);
            assert.deepStrictEqual(declRule('stop-color'), [`#${groupId} .tone`]);
            assert.deepStrictEqual(new Set(declRule('stop-opacity').join(',').split(',')), new Set([String.raw`#ic-v1\.2 .tone`, `#${groupId} .tone`]));
            assert.deepStrictEqual(declRule('animation'), [String.raw`#ic-v1\.2 .accent`]);
            const keyframe = Option.getOrThrow(Option.fromUndefinedOr(cssNodes.find((node) => node.type === 'atrule' && node.name === 'keyframes')));
            const animation = Option.getOrThrow(Option.fromUndefinedOr(cssNodes.find((node) => node.type === 'decl' && node.prop === 'animation')));
            assert.notStrictEqual(keyframe.type === 'atrule' ? keyframe.params : undefined, 'pulse');
            assert.strictEqual(animation.type === 'decl' ? animation.value : undefined, `${keyframe.type === 'atrule' ? keyframe.params : ''} 1s`);
        }),
    );

    suite.effect('avoids a collision between a symbol ID and a hoisted definition', () =>
        Effect.gen(function* () {
            const master = yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><defs><linearGradient id="g"/></defs><rect fill="url(#g)" width="16" height="16"/></svg>');
            const sprite = yield* SpriteSheet.build({ _s0_g: master });
            const nodes = Master.descendants(yield* Master.parseSvgRoot(sprite.svg, 'salted'));
            const grad = Option.getOrThrow(Option.fromUndefinedOr(nodes.find(({ localName }) => localName === 'linearGradient')));
            assert.notStrictEqual(grad.attributes['id'], '_s0_g');
            assert.strictEqual(nodes.find(({ localName }) => localName === 'rect')?.attributes['fill'], `url(#${grad.attributes['id']})`);
        }),
    );

    suite.effect('refuses conflicting namespace declarations across masters', () =>
        Effect.gen(function* () {
            const [nsA, nsB] = yield* Effect.all([
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" xmlns:ext="urn:alpha" viewBox="0 0 16 16"><rect width="16" height="16"/></svg>'),
                Master.parse('<svg xmlns="http://www.w3.org/2000/svg" xmlns:ext="urn:beta" viewBox="0 0 16 16"><rect width="16" height="16"/></svg>'),
            ]);
            const error = yield* Effect.flip(SpriteSheet.build({ first: nsA, second: nsB }));
            assert.deepStrictEqual(error.reason, { _tag: 'Conflict', key: 'xmlns:ext' });
        }),
    );

    suite.effect('refuses empty maps and invalid public identifiers', () =>
        Effect.gen(function* () {
            const master = yield* Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><rect width="16" height="16"/></svg>');
            const [empty, badPrefix, badName] = yield* Effect.all([Effect.flip(SpriteSheet.build({})), Effect.flip(SpriteSheet.build({ ok: master }, { prefix: '1bad' })), Effect.flip(SpriteSheet.build({ 'bad name': master }))]);
            assert.deepStrictEqual(empty.reason, { _tag: 'Missing', names: ['symbol'] });
            assert.deepStrictEqual(badPrefix.reason, { _tag: 'Attribute', name: 'id', value: '1bad' });
            assert.deepStrictEqual(badName.reason, { _tag: 'Attribute', name: 'id', value: 'bad name' });
        }),
    );
});
