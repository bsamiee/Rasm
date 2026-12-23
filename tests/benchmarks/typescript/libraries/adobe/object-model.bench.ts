import { Workload } from '@rasm/bench/workload';
import { Containment } from '@rasm/object-model/containment';
import { encode } from '@rasm/object-model/encode.es5';
import { Specifier } from '@rasm/object-model/specifier';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);
const Named = Schema.Struct({ name: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeSync(Json);
const decodeJson = Schema.decodeSync(Json);
const decodeSpecifier = Schema.decodeSync(Specifier.FromString);
const isDocument = Schema.is(Schema.Struct({ kind: Schema.Literal('document'), name: Schema.String }))<object>;
const isLayer = Schema.is(Schema.Struct({ kind: Schema.Literal('layer'), name: Schema.String }))<object>;

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/object-model', () => {
    it('object paths and value encoding over a layer tree', async ({ bench, random }) => {
        await Workload.measure(
            bench,
            [100, 1000].map((count) => {
                const source = random.fork(`layers ${count}`);
                const root = {
                    documents: Array.makeBy(2, (document) => ({
                        kind: 'document',
                        name: `Plan "${document}" \\ Proof.indd`,
                        layers: Array.makeBy(5, (group) => ({
                            kind: 'layer',
                            name: `Group ${group}`,
                            layers: Array.makeBy(count / 10, (index) => ({
                                kind: 'layer',
                                name: `Ink ${group}/${index} — 版本`,
                                opacity: index % 11 === 0 ? Number.NaN : source.float(),
                                bounds: [index * 2, index * 3, index % 17 === 0 ? Number.POSITIVE_INFINITY : index * 2 + 100, index * 3 + 200],
                                style: index % 3 === 0 ? undefined : 'Body Text',
                            })),
                        })),
                    })),
                };
                const leaves = root.documents.flatMap((document) =>
                    document.layers.flatMap((group) => group.layers.map((leaf) => ({ leaf, owners: [[leaf, group] as const, [group, document] as const], path: `/document[@name=${encodeJson(document.name)}]/layer[@name=${encodeJson(group.name)}]/layer[@name=${encodeJson(leaf.name)}]` }))),
                );
                const owners = new Map<object, object>(leaves.flatMap(Struct.get('owners')));
                const containment = new Containment(root, {
                    document: Containment.kind({ items: ({ documents }: typeof root) => documents, key: Named, is: isDocument }),
                    layer: Containment.kind({ items: (owner: { readonly layers?: { readonly length: number } }) => owner.layers, nested: true, key: Named, is: isLayer, owner: (value) => owners.get(value) }),
                });
                const last = Option.getOrThrow(Array.last(leaves));
                return [count, { root, encoded: decodeJson(encodeJson(root)), containment, leaves, last: { ...last, specifier: decodeSpecifier(last.path) } }] as const;
            }),
            (workload) => [
                workload('containment.reference layers', { work: ({ containment, leaves }) => leaves.map(({ leaf }) => Option.getOrThrow(containment.reference(leaf)).specifier), verify: (paths, { leaves }) => assert.deepStrictEqual(paths, leaves.map(Struct.get('path'))) }),
                workload('containment.resolve last of layers', { work: ({ containment, last }) => Effect.runPromise(containment.resolve(last.specifier)), verify: (found, { last }) => assert.strictEqual<object>(found, last.leaf) }),
                workload('encode layers', { work: ({ root }) => encode(root), verify: (value, { encoded }) => assert.deepStrictEqual(value, encoded) }),
            ],
        );
    });
});
