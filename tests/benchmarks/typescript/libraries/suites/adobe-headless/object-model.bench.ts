import { isDeepStrictEqual } from 'node:util';
import { Containment } from '@rasm/object-model/containment';
import { encode } from '@rasm/object-model/encode.es5';
import { Specifier } from '@rasm/object-model/specifier';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Equivalence, Number, Option, Schema, Struct } from 'effect';
import { describe, it, type RandomSource } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const Named = Schema.Struct({ name: Schema.String });
const isDocument = Schema.is(Schema.Struct({ kind: Schema.Literal('document'), name: Schema.String }))<object>;
const isLayer = Schema.is(Schema.Struct({ kind: Schema.Literal('layer'), name: Schema.String }))<object>;
const decodeSpecifier = Schema.decodeEffect(Specifier.FromString);
const quote = Schema.encodeSync(Schema.fromJsonString(Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildHierarchy = (leaves: number) => {
    const documents = Array.makeBy(5, (documentIndex) => ({
        kind: 'document',
        name: `Plan "${documentIndex}" \\ Proof.indd`,
        layers: Array.makeBy(4, (groupIndex) => ({
            kind: 'layer',
            name: `Group ${groupIndex}`,
            layers: Array.makeBy(leaves, (index) => ({
                kind: 'layer',
                name: `Ink ${groupIndex}/${index} — 版本`,
                opacity: (index % 100) / 100,
            })),
        })),
    }));
    const root = { documents };
    const owners = new Map<object, object>(documents.flatMap((document) => document.layers.flatMap((group) => [[group, document], ...group.layers.map((layer): [object, object] => [layer, group])])));
    const containment = new Containment(root, {
        document: Containment.kind({ items: ({ documents: held }: typeof root) => held, key: Named, is: isDocument }),
        layer: Containment.kind({
            items: (owner: { readonly layers?: { readonly length: number } }) => owner.layers,
            nested: true,
            key: Named,
            is: isLayer,
            owner: (value) => owners.get(value),
        }),
    });
    const targets = documents.flatMap((document) =>
        document.layers.flatMap((group) =>
            group.layers.map((target) => ({
                target,
                specifier: `/document[@name=${quote(document.name)}]/layer[@name=${quote(group.name)}]/layer[@name=${quote(target.name)}]`,
                descendant: `/document[@name=${quote(document.name)}]//layer[@name=${quote(target.name)}]`,
            })),
        ),
    );
    return { containment, targets };
};

const resolveAll = ({ containment, targets }: ReturnType<typeof buildHierarchy>, locator: 'specifier' | 'descendant') => Effect.runPromise(Effect.forEach(targets, (target) => decodeSpecifier(target[locator]).pipe(Effect.flatMap((specifier) => containment.resolve(specifier)))));

const buildHostTree = (branches: number, leaves: number, random: RandomSource) => {
    const graph = {
        document: 'Signage — Proof.indd',
        groups: Array.makeBy(branches, (branch) => ({
            name: `Group "${branch}"`,
            opacity: branch % 11 === 0 ? globalThis.Number.NaN : random.next(),
            bounds: [random.next() * 100, random.next() * 100, branch % 17 === 0 ? globalThis.Number.POSITIVE_INFINITY : 420],
            items: Array.makeBy(leaves, (leaf) => ({
                name: `Item-${branch}-${leaf}`,
                visible: leaf % 2 === 0,
                bounds: [leaf * 2, leaf * 3, leaf * 2 + 100, leaf * 3 + 200],
                weight: random.int(1, 100),
                style: leaf % 3 === 0 ? undefined : 'Body Text',
            })),
        })),
    };
    const expected = {
        ...graph,
        groups: graph.groups.map((group, branch) => ({
            ...group,
            opacity: branch % 11 === 0 ? null : group.opacity,
            bounds: group.bounds.map((value, index) => (index === 2 && branch % 17 === 0 ? null : value)),
            items: group.items.map(({ style, ...item }, leaf) => (leaf % 3 === 0 ? item : { ...item, style })),
        })),
    };
    return { graph, expected };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/object-model nested specifier and ES5 value encoding', () => {
    it('references named sublayers and resolves explicit and descendant paths', async ({ bench }) => {
        const rows = Array.map(Array.make(5, 50), (leaves) => {
            const fixture = buildHierarchy(leaves);
            const isResolved = (resolved: readonly object[]) => Equivalence.Array(Equivalence.strictEqual<object>())(resolved, fixture.targets.map(Struct.get('target')));
            return [
                BenchmarkCase.sync(bench, `containment.reference ${fixture.targets.length} nested layers`, {
                    work: () => fixture.targets.map(({ target }) => Option.getOrThrow(fixture.containment.reference(target))),
                    validate: (references) => Equivalence.Array(Equivalence.String)(references.map(Struct.get('specifier')), fixture.targets.map(Struct.get('specifier'))),
                }),
                BenchmarkCase.async(bench, `containment.parse+resolve ${fixture.targets.length} explicit paths`, { work: () => resolveAll(fixture, 'specifier'), validate: isResolved }),
                BenchmarkCase.async(bench, `containment.parse+resolve ${fixture.targets.length} descendant paths`, { work: () => resolveAll(fixture, 'descendant'), validate: isResolved }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });

    it('normalizes document graph values to ES5-safe JSON including non-finite numbers and absent fields', async ({ bench, random }) => {
        const rows = Array.map(Array.make({ branches: 5, leaves: 20 }, { branches: 20, leaves: 50 }), ({ branches, leaves }) => {
            const { graph, expected } = buildHostTree(branches, leaves, random.fork(`${branches}x${leaves}`));
            return [
                BenchmarkCase.sync(bench, `encode.es5 ${Number.sumAll(graph.groups.map(({ items }) => items.length))} layer values`, {
                    work: () => encode(graph),
                    validate: (encoded) => isDeepStrictEqual(encoded, expected),
                }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });
});
