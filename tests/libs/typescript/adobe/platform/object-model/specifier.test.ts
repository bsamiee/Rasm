import { assert, describe, it } from '@effect/vitest';
import { Specifier } from '@rasm/object-model/specifier';
import { Array, Equal, Hash, Option, Schema } from 'effect';
import { TestSchema } from 'effect/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Steps = Schema.Array(Schema.Tuple([Schema.Literals(['page', '@color']), Schema.Union([Schema.Undefined, Schema.Literals([0, 1]), Schema.Struct({ name: Schema.Literals([0, '0']) })])])).check(Schema.isMaxLength(2));

// --- [FIXTURES] ------------------------------------------------------------------------

const buildSpecifier = Array.reduce(Specifier.root, (owner: Specifier, [kind, selector]: (typeof Steps.Type)[number]) => owner.child(kind, selector));

// --- [TESTS] ---------------------------------------------------------------------------

describe(Specifier, () => {
    it.effect('reads back every path it writes', () => new TestSchema.Asserts(Specifier.FromString).verifyRoundTripEffect());

    it.prop('equals and hashes as another specifier of its path, and equals no other', { one: Steps, other: Steps }, ({ one, other }) => {
        const specifier = buildSpecifier(one);
        const compared = buildSpecifier(other);
        const decodedSpecifier = Schema.decodeSync(Specifier.FromString)(specifier.path);
        assert.deepStrictEqual([Equal.equals(specifier, decodedSpecifier), Hash.hash(specifier) === Hash.hash(decodedSpecifier), Equal.equals(specifier, compared)], [true, true, specifier.path === compared.path]);
    });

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
        { text: '/', expected: { isRoot: true, isProperty: false, isCollection: false, parent: '/', collection: '/', leaf: '/' } },
        { text: '/document[2]/@color', expected: { isRoot: false, isProperty: true, isCollection: false, parent: '/document[2]', collection: '/document[2]/@color', leaf: '@color' } },
        { text: '/document[2]/page[@name="i"]', expected: { isRoot: false, isProperty: false, isCollection: false, parent: '/document[2]', collection: '/document[2]/page', leaf: 'page[@name="i"]' } },
        { text: '/document[2]/page', expected: { isRoot: false, isProperty: false, isCollection: true, parent: '/document[2]', collection: '/document[2]/page', leaf: 'page' } },
        { text: '(/document[0]/page[1] to /document[2]/page[-1])', expected: { isRoot: false, isProperty: false, isCollection: false, parent: '/document[0]', collection: '/document[0]/page', leaf: 'page[1] to page[-1]' } },
    ])('places $text among its parent, collection, and kinds', ({ text, expected }) => {
        const specifier = Schema.decodeSync(Specifier.FromString)(text);
        const { isRoot, isProperty, isCollection, leaf } = specifier;
        assert.deepStrictEqual({ isRoot, isProperty, isCollection, parent: specifier.parent().path, collection: specifier.collection().path, leaf }, expected);
    });

    it.each([
        { text: '/document[@name="Ink"]', name: Option.some('Ink'), id: Option.none() },
        { text: '/document[@name=7]', name: Option.some('7'), id: Option.none() },
        { text: '/document[@id=7]', name: Option.none(), id: Option.some('7') },
        { text: '/document[@id=7]/page[0]', name: Option.none(), id: Option.none() },
        { text: '(/document[@id=7] to /document[@id=9])', name: Option.none(), id: Option.none() },
    ])('answers name $name and id $id as the keys that select $text', ({ text, name, id }) => {
        const specifier = Schema.decodeSync(Specifier.FromString)(text);
        assert.deepStrictEqual({ name: specifier.key('name'), id: specifier.key('id') }, { name, id });
    });

    it.each([
        { specifier: Specifier.root.child('document', { id: 41 }).child('layer', { name: 'Ink "B"' }), path: String.raw`/document[@id=41]/layer[@name="Ink \"B\""]` },
        { specifier: Specifier.root.child('document', -1).child('@color'), path: '/document[-1]/@color' },
    ])('builds $path step by step', ({ specifier, path }) => {
        assert.deepStrictEqual([specifier.path, specifier], [path, Schema.decodeSync(Specifier.FromString)(path)]);
    });
});
