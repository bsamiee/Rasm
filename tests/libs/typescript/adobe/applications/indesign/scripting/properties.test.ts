import { assert, it, layer } from '@effect/vitest';
import { InDesign } from '@rasm/indesign/scripting/application';
import { Properties } from '@rasm/indesign/scripting/properties';
import { Cause, Effect, Exit, Function, Option, Schema } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign, inDesignTestLayer } from '#/fake-indesign';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { kind: 'FindChangeInnerShadowSetting', held: {}, field: 'distance', access: 'write', blocked: true },
    { kind: 'FindChangeDropShadowSetting', held: {}, field: 'xOffset', access: 'write', blocked: true },
    { kind: 'FindChangeInnerShadowSetting', held: {}, field: 'yOffset', access: 'read', blocked: true },
    { kind: 'FindChangeInnerShadowSetting', held: {}, field: 'opacity', access: 'read', blocked: false },
    { kind: 'EventListener', held: { handler: Function.constUndefined }, field: 'handler', access: 'read', blocked: true },
    { kind: 'EventListener', held: { handler: Function.constUndefined }, field: 'properties', access: 'read', blocked: true },
    { kind: 'EventListener', held: { handler: Function.constUndefined }, field: 'handler', access: 'write', blocked: false },
    { kind: 'MenuAction', held: { id: 26_995, invoke: Function.constUndefined }, field: 'enabled', access: 'read', blocked: false },
    { kind: 'MenuAction', held: { id: 26_996, invoke: Function.constUndefined }, field: 'enabled', access: 'read', blocked: true },
    { kind: 'MenuAction', held: { id: 27_015, invoke: Function.constUndefined }, field: 'properties', access: 'read', blocked: true },
    { kind: 'MenuAction', held: { id: 27_016, invoke: Function.constUndefined }, field: 'properties', access: 'read', blocked: false },
] as const)('blocks a $access of $field on $kind $held where InDesign crashes: $blocked', ({ kind, held, field, access, blocked }) => {
    assert.strictEqual(Option.isSome(Properties.unavailable(FakeInDesign.domObject(kind, '/', { ...held }), field, access)), blocked);
});

it('encodes objects as references, collections by count, maps as records and sets as arrays, dropping the name of an invalid object', () => {
    const page = FakeInDesign.domObject('Page', '/document[0]/page[@id=4]', { name: '4' });
    const stale = FakeInDesign.domObject('Page', '/document[0]/page[@id=9]', { name: 'old', isValid: false });
    const pages = { constructorName: 'Pages', length: 2, everyItem: () => ({ toSpecifier: () => '/document[0]/page', getElements: () => [page, stale] }) };
    assert.deepStrictEqual(
        Properties.encoded({
            page,
            stale,
            pages,
            sizes: new Map([
                ['w', 12],
                ['h', 18],
            ]),
            tags: new Set(['a', 'b']),
        }),
        { page: { type: 'Page', specifier: '/document[0]/page[@id=4]', name: '4', valid: true }, stale: { type: 'Page', specifier: '/document[0]/page[@id=9]', valid: false }, pages: { type: 'Pages', specifier: '/document[0]/page', length: 2 }, sizes: { w: 12, h: 18 }, tags: ['a', 'b'] },
    );
});

it.effect('picks the declared fields of each collection item, leaving out a refused optional read and every undeclared field', () => {
    const document = FakeInDesign.domObject('Document', '/document[0]', {
        name: 'Draft',
        pages: FakeInDesign.collection([
            { label: 'A', hidden: true },
            { label: 'B', hidden: false },
        ]),
        get refused(): string {
            throw new Error('unavailable');
        },
        unlisted: 'not requested',
    });
    const shape = Schema.Struct({ name: Schema.String, pages: Schema.Array(Schema.Struct({ label: Schema.String })), refused: Schema.optionalKey(Schema.String), supplied: Schema.Int });
    return Effect.map(
        Properties.pick(shape, document, () => ({ supplied: 42 })),
        (picked) => assert.deepStrictEqual(picked, { name: 'Draft', pages: [{ label: 'A' }, { label: 'B' }], supplied: 42 }),
    );
});

layer(inDesignTestLayer, { buildPerTest: true })('Properties', (suite) => {
    suite.effect(
        'reads the fields of a shadow setting one by one, never touching a field InDesign crashes on',
        Effect.fnUntraced(function* () {
            const crash = vi.fn<() => never>(() => {
                throw new Error('InDesign crashed');
            });
            const setting = FakeInDesign.domObject('FindChangeDropShadowSetting', '/findObjectPreferences/dropShadowSettings', {
                opacity: 35,
                get properties() {
                    return crash();
                },
                get angle() {
                    return crash();
                },
            });
            const held = yield* Properties.all(setting);
            assert.propertyVal(held, 'opacity', 35);
            assert.notProperty(held, 'angle');
            assert.isEmpty(crash.mock.calls);
        }),
    );

    suite.effect(
        'decodes a member name to its enumerator, and refuses a name the enumeration lacks',
        Effect.fnUntraced(function* () {
            const host = yield* InDesign;
            const decode = Properties.decode({}, ['DigitsTypeOptions']);
            assert.deepStrictEqual(yield* decode('FARSI_DIGITS'), host.DigitsTypeOptions.FARSI_DIGITS);
            assert.include(yield* decode('ROMAN_DIGITS').pipe(Effect.asVoid, Effect.flip), { _tag: 'SearchError', subject: 'DigitsTypeOptions member' });
        }),
    );

    suite.effect(
        'plans nested writes without applying them, then applies each under its dotted field path',
        Effect.fnUntraced(function* () {
            const ink = FakeInDesign.domObject('Layer', '/document[0]/layer[0]', { name: 'Ink' });
            const document = FakeInDesign.domObject('Document', '/document[0]', { label: '', activeLayer: ink });
            const plan = yield* Properties.write(document, { label: 'proof', activeLayer: { name: 'Line art' } });
            assert.deepStrictEqual([document.label, ink.name], ['', 'Ink']);
            assert.sameMembers([...(yield* plan)], ['label', 'activeLayer.name']);
            assert.deepStrictEqual([document.label, ink.name], ['proof', 'Line art']);
        }),
    );

    suite.effect(
        'refuses every field the object lacks at once, and writes none of the fields it holds',
        Effect.fnUntraced(function* () {
            const page = FakeInDesign.domObject('Page', '/page[0]', { label: 'before' });
            const exit = yield* Effect.exit(Properties.write(page, { missingA: 1, label: 'after', missingB: 2 }));
            assert.sameMembers(Exit.match(exit, { onSuccess: () => [], onFailure: (cause) => cause.reasons.filter(Cause.isFailReason).map(({ error }) => (error._tag === 'SearchError' ? Option.getOrUndefined(error.query) : error._tag)) }), ['missingA', 'missingB']);
            assert.strictEqual(page.label, 'before');
        }),
    );
});
