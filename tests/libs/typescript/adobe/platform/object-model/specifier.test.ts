import { assert, describe, it } from '@effect/vitest';
import { Specifier } from '@rasm/object-model/specifier';
import { Option, Schema } from 'effect';
import { TestSchema } from 'effect/testing';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Specifier, () => {
    it.effect('reads back every path it writes', () => new TestSchema.Asserts(Specifier.FromString).verifyRoundTripEffect());

    it('reads a range whose quoted name holds the range word', () => {
        assert.deepStrictEqual(
            Schema.decodeSync(Specifier.FromString)(String.raw`(/document[@name="Plan to \"B\""]/page[0] to /document[0]//page[-1])`),
            Specifier.make({
                steps: [
                    { separator: '/', kind: 'document', selector: { _tag: 'Key', key: 'name', value: 'Plan to "B"' } },
                    { separator: '/', kind: 'page', selector: { _tag: 'Index', index: 0 } },
                ],
                end: [
                    { separator: '/', kind: 'document', selector: { _tag: 'Index', index: 0 } },
                    { separator: '//', kind: 'page', selector: { _tag: 'Index', index: -1 } },
                ],
            }),
        );
    });

    it.each(['', 'document[0]', '/document[1.5]', '/document[@name=Ink]', '/document[@name="Ink]', '/document[@name="Ink"]trailing', '(/document[0]/page[0] to )', '( to /document[0]/page[0])'])('refuses to read %j', (text) => {
        assert.deepStrictEqual(Schema.decodeOption(Specifier.FromString)(text), Option.none());
    });

    it.each([
        { text: String.raw`/document[@name="\u0041"]`, path: '/document[@name="A"]' },
        { text: '/page[-0]', path: '/page[0]' },
    ])('writes $text as $path', ({ text, path }) => {
        assert.strictEqual(Schema.decodeSync(Specifier.FromString)(text).path, path);
    });

    it.each([
        { text: '/', expected: { root: true, parent: '/', withoutSelector: '/', isProperty: false, leaf: '/' } },
        { text: '/document[2]/@color', expected: { root: false, parent: '/document[2]', withoutSelector: '/document[2]/@color', isProperty: true, leaf: '@color' } },
        { text: '/document[2]/page[@name="i"]', expected: { root: false, parent: '/document[2]', withoutSelector: '/document[2]/page', isProperty: false, leaf: 'page[@name="i"]' } },
        { text: '(/document[0]/page[1] to /document[2]/page[-1])', expected: { root: false, parent: '/document[0]', withoutSelector: '/document[0]/page', isProperty: false, leaf: 'page[1] to page[-1]' } },
    ])('places $text among its parent, siblings, and properties', ({ text, expected }) => {
        const { root, parent, withoutSelector, isProperty, leaf } = Schema.decodeSync(Specifier.FromString)(text);
        assert.deepStrictEqual({ root, parent, withoutSelector, isProperty, leaf }, expected);
    });

    it.each([
        { text: '/document[@name="Ink"]', name: Option.some('Ink'), idKind: Option.none() },
        { text: '/document[@name=7]', name: Option.some('7'), idKind: Option.none() },
        { text: '/document[@id=7]', name: Option.none(), idKind: Option.some('document') },
        { text: '/document[@id=7]/page[0]', name: Option.none(), idKind: Option.none() },
        { text: '(/document[@id=7] to /document[@id=9])', name: Option.none(), idKind: Option.none() },
    ])('answers $name as the name and $idKind as the kind an id selects in $text', ({ text, name, idKind }) => {
        const specifier = Schema.decodeSync(Specifier.FromString)(text);
        assert.deepStrictEqual({ name: specifier.name, idKind: specifier.idKind }, { name, idKind });
    });

    it.each([
        { built: Specifier.root.child('document', { id: 41 }).child('layer', { name: 'Ink "B"' }), path: String.raw`/document[@id=41]/layer[@name="Ink \"B\""]` },
        { built: Specifier.root.child('document', -1).child('@color'), path: '/document[-1]/@color' },
    ])('builds $path step by step', ({ built, path }) => {
        assert.deepStrictEqual([built.path, built], [path, Schema.decodeSync(Specifier.FromString)(path)]);
    });

    it.each([
        { text: '/document[2]/page[@name="i"]', collection: '/document[2]/page' },
        { text: '/document[2]/@color', collection: '/document[2]/@color' },
        { text: '/', collection: '/' },
    ])('names $collection as the collection $text is selected from', ({ text, collection }) => {
        assert.strictEqual(Schema.decodeSync(Specifier.FromString)(text).collection.path, collection);
    });
});
