import { Containment } from '@rasm/object-model/containment';
import { encode } from '@rasm/object-model/encode.es5';
import { Specifier } from '@rasm/object-model/specifier';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Prng } from '@rasm/testing/bench/prng';
import { Sink } from '@rasm/testing/bench/sink';
import { Array, Effect, Number, Option, Schema } from 'effect';
import { describe, expect, it } from 'vitest';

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

const referenceAll = ({ containment, targets }: ReturnType<typeof buildHierarchy>) => targets.map(({ target }) => Option.getOrThrow(containment.reference(target)));

const resolveAll = ({ containment, targets }: ReturnType<typeof buildHierarchy>, locator: 'specifier' | 'descendant') => Effect.runPromise(Effect.forEach(targets, (target) => decodeSpecifier(target[locator]).pipe(Effect.flatMap((specifier) => containment.resolve(specifier)))));

const buildHostTree = (branches: number, leaves: number) => {
    const rng = Prng.lcg(2026);
    const graph = {
        document: 'Signage — Proof.indd',
        groups: Array.makeBy(branches, (branch) => ({
            name: `Group "${branch}"`,
            opacity: branch % 11 === 0 ? globalThis.Number.NaN : rng.nextUnit(),
            bounds: [rng.nextUnit() * 100, rng.nextUnit() * 100, branch % 17 === 0 ? globalThis.Number.POSITIVE_INFINITY : 420],
            items: Array.makeBy(leaves, (leaf) => ({
                name: `Item-${branch}-${leaf}`,
                visible: leaf % 2 === 0,
                bounds: [leaf * 2, leaf * 3, leaf * 2 + 100, leaf * 3 + 200],
                weight: rng.nextInt(1, 100),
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
        const workloads = [buildHierarchy(5), buildHierarchy(50)];
        await Promise.all(
            workloads.map(async (fixture) => {
                const references = referenceAll(fixture);
                expect(references.map(({ specifier }) => specifier)).toEqual(fixture.targets.map(({ specifier }) => specifier));
                const [explicit, descendant] = await Promise.all([resolveAll(fixture, 'specifier'), resolveAll(fixture, 'descendant')]);
                Oracle.verify('object-model.resolve.identity', explicit.length === fixture.targets.length && descendant.length === fixture.targets.length && fixture.targets.every(({ target }, index) => explicit[index] === target && descendant[index] === target));
            }),
        );
        const registrations = workloads.map((fixture) => [
            bench(`containment.reference ${fixture.targets.length} nested layers`, () => Sink.consume(referenceAll(fixture))),
            bench(`containment.parse+resolve ${fixture.targets.length} explicit paths`, async () => Sink.consume(await resolveAll(fixture, 'specifier'))),
            bench(`containment.parse+resolve ${fixture.targets.length} descendant paths`, async () => Sink.consume(await resolveAll(fixture, 'descendant'))),
        ]);
        const results = await bench.compare(...registrations.flat());
        Array.zip(Array.getUnsafe(registrations, 0), Array.getUnsafe(registrations, registrations.length - 1)).forEach((pair) => Oracle.scale(results, pair));
    });

    it('normalizes document graph values to ES5-safe JSON including non-finite numbers and absent fields', async ({ bench }) => {
        const workloads = [buildHostTree(5, 20), buildHostTree(20, 50)];
        workloads.forEach(({ graph, expected }) => {
            expect(encode(graph)).toEqual(expected);
        });
        const registrations = workloads.map(({ graph }) => bench(`encode.es5 ${Number.sumAll(graph.groups.map(({ items }) => items.length))} layer values`, () => Sink.consume(encode(graph))));
        const results = await bench.compare(...registrations);
        Oracle.scale(results, registrations);
    });
});
