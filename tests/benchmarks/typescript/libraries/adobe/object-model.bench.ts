import { Containment } from '@rasm/object-model/containment';
import { encode } from '@rasm/object-model/encode.es5';
import { Specifier } from '@rasm/object-model/specifier';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Equivalence, Option, Schema, Struct } from 'effect';
import { assert, describe, it, type RandomSource } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(10, 1000);

// --- [MODELS] --------------------------------------------------------------------------

const Named = Schema.Struct({ name: Schema.String });
const isDocument = Schema.is(Schema.Struct({ kind: Schema.Literal('document'), name: Schema.String }))<object>;
const isLayer = Schema.is(Schema.Struct({ kind: Schema.Literal('layer'), name: Schema.String }))<object>;
const decodeSpecifier = Schema.decodeEffect(Specifier.FromString);
const quote = Schema.encodeSync(Schema.fromJsonString(Schema.String));
const sameTargets = Equivalence.Array(Equivalence.strictEqual<object>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const layerTree = (nodes: number, random: RandomSource) => {
    const documents = Array.makeBy(2, (documentIndex) => ({
        kind: 'document',
        name: `Plan "${documentIndex}" \\ Proof.indd`,
        layers: Array.makeBy(5, (groupIndex) => ({
            kind: 'layer',
            name: `Group ${groupIndex}`,
            layers: Array.makeBy(nodes / 10, (index) => ({
                kind: 'layer',
                name: `Ink ${groupIndex}/${index} — 版本`,
                opacity: index % 11 === 0 ? Number.NaN : random.float(),
                bounds: [index * 2, index * 3, index % 17 === 0 ? Number.POSITIVE_INFINITY : index * 2 + 100, index * 3 + 200],
                style: index % 3 === 0 ? undefined : 'Body Text',
            })),
        })),
    }));
    const root = { documents };
    const owners = new Map<object, object>(Array.flatMap(documents, (document) => Array.flatMap(document.layers, (group) => [[group, document], ...Array.map(group.layers, (leaf): [object, object] => [leaf, group])])));
    return {
        root,
        containment: new Containment(root, {
            document: Containment.kind({ items: ({ documents: held }: typeof root) => held, key: Named, is: isDocument }),
            layer: Containment.kind({ items: (owner: { readonly layers?: { readonly length: number } }) => owner.layers, nested: true, key: Named, is: isLayer, owner: (value) => owners.get(value) }),
        }),
        targets: Array.flatMap(documents, (document) =>
            Array.flatMap(document.layers, (group) =>
                Array.map(group.layers, (target) => ({
                    target,
                    specifier: `/document[@name=${quote(document.name)}]/layer[@name=${quote(group.name)}]/layer[@name=${quote(target.name)}]`,
                    descendant: `/document[@name=${quote(document.name)}]//layer[@name=${quote(target.name)}]`,
                })),
            ),
        ),
        encoded: {
            documents: Array.map(documents, (document) => ({
                ...document,
                layers: Array.map(document.layers, (group) => ({
                    ...group,
                    layers: Array.map(group.layers, ({ style, opacity, bounds, ...leaf }) => ({
                        ...leaf,
                        opacity: Number.isNaN(opacity) ? null : opacity,
                        bounds: Array.map(bounds, (value) => (Number.isFinite(value) ? value : null)),
                        ...(style === undefined ? {} : { style }),
                    })),
                })),
            })),
        },
    };
};

const resolveAll = ({ containment, targets }: ReturnType<typeof layerTree>, locator: 'specifier' | 'descendant') => Effect.runPromise(Effect.forEach(targets, (target) => decodeSpecifier(target[locator]).pipe(Effect.flatMap((specifier) => containment.resolve(specifier)))));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/object-model', () => {
    it('containment reference and resolve, and ES5 value encoding', async ({ bench, random }) => {
        const rows = Array.map(SIZES, (nodes) => {
            const tree = layerTree(nodes, random.fork(String(nodes)));
            const expected = Array.map(tree.targets, Struct.get('target'));
            return [
                BenchmarkCase.sync(bench, `containment.reference ${nodes} nested layers`, {
                    work: () => Array.map(tree.targets, ({ target }) => Option.getOrThrow(tree.containment.reference(target))),
                    validate: (references) => assert.deepStrictEqual(Array.map(references, Struct.get('specifier')), Array.map(tree.targets, Struct.get('specifier'))),
                }),
                BenchmarkCase.async(bench, `containment.resolve ${nodes} explicit paths`, { work: () => resolveAll(tree, 'specifier'), validate: (resolved) => assert.isTrue(sameTargets(resolved, expected)) }),
                BenchmarkCase.async(bench, `containment.resolve ${nodes} descendant paths`, { work: () => resolveAll(tree, 'descendant'), validate: (resolved) => assert.isTrue(sameTargets(resolved, expected)) }),
                BenchmarkCase.sync(bench, `encode.es5 ${nodes} layer values`, { work: () => encode(tree.root), validate: (encoded) => assert.deepStrictEqual<unknown>(encoded, tree.encoded) }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
