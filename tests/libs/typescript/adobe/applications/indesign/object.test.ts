import { assert, it } from '@effect/vitest';
import { InDesign } from '@rasm/indesign/application';
import { InDesignObject } from '@rasm/indesign/object';
import { Cause, Effect, Exit, Function, Option, Record, Schema } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign } from '#/fake-indesign';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('reads objects as references, collections by count, maps as records and sets as arrays, dropping the name of an invalid object', () => {
    const page = FakeInDesign.domObject('Page', '/document[0]/page[@id=4]', { name: '4' });
    const stale = FakeInDesign.domObject('Page', '/document[0]/page[@id=9]', { name: 'old', isValid: false });
    const pages = { constructorName: 'Pages', length: 2, everyItem: () => ({ toSpecifier: () => '/document[0]/page', getElements: () => [page, stale] }) };
    const fields = Record.map(
        {
            page,
            stale,
            pages,
            sizes: new Map([
                ['w', 12],
                ['h', 18],
            ]),
            tags: new Set(['a', 'b']),
        },
        Function.identity,
    );
    return Effect.map(
        new InDesignObject({ object: page }).read(Schema.Struct({ fieldValues: Schema.JsonObject }), () => ({ fieldValues: Effect.succeed(fields) })),
        ({ fieldValues }) =>
            assert.deepStrictEqual(fieldValues, {
                page: { type: 'Page', specifier: '/document[0]/page[@id=4]', name: '4', valid: true },
                stale: { type: 'Page', specifier: '/document[0]/page[@id=9]', valid: false },
                pages: { type: 'Pages', specifier: '/document[0]/page', length: 2 },
                sizes: { w: 12, h: 18 },
                tags: ['a', 'b'],
            }),
    );
});

it.effect('picks the declared fields of each collection item, leaving out a refused optional read and every undeclared field', () => {
    const document = FakeInDesign.domObject('Document', '/document[0]', {
        name: 'Draft',
        pages: FakeInDesign.collection([
            { label: 'A', hidden: true },
            { label: 'B', hidden: false },
        ]),
        get unreadable(): string {
            throw new Error('unavailable');
        },
        unlisted: 'not requested',
    });
    const shape = Schema.Struct({ name: Schema.String, pages: Schema.Array(Schema.Struct({ label: Schema.String })), unreadable: Schema.optionalKey(Schema.String), supplied: Schema.Int });
    return Effect.map(
        new InDesignObject({ object: document }).read(shape, () => ({ supplied: Effect.succeed(42) })),
        (picked) => assert.deepStrictEqual(picked, { name: 'Draft', pages: [{ label: 'A' }, { label: 'B' }], supplied: 42 }),
    );
});

FakeInDesign.suite('InDesignObject', (suite) => {
    suite.effect.each([
        { kind: 'FindChangeDropShadowSetting', id: 0, crashing: ['angle', 'distance', 'xOffset', 'yOffset'], harmless: { opacity: 35 } },
        { kind: 'FindChangeInnerShadowSetting', id: 0, crashing: ['angle', 'distance', 'xOffset', 'yOffset'], harmless: { opacity: 35 } },
        { kind: 'EventListener', id: 0, crashing: ['handler'], harmless: { eventType: 'afterOpen' } },
        { kind: 'MenuAction', id: 26_996, crashing: ['enabled', 'checked'], harmless: { title: 'Stylistic Set 1' } },
        { kind: 'MenuAction', id: 27_015, crashing: ['enabled', 'checked'], harmless: { title: 'Stylistic Set 20' } },
        { kind: 'MenuAction', id: 26_995, crashing: [], harmless: { enabled: true, checked: false } },
        { kind: 'MenuAction', id: 27_016, crashing: [], harmless: { enabled: true, checked: false } },
    ])(
        'reads $kind $id without touching $crashing, on which InDesign crashes',
        Effect.fnUntraced(function* ({ kind, id, crashing, harmless }) {
            const crash = vi.fn<() => never>(() => {
                throw new Error('InDesign crashed');
            });
            const object = FakeInDesign.domObject(kind, `/${kind}[0]`, { id, invoke: () => undefined, handler: undefined, ...harmless, properties: harmless });
            Object.defineProperties(
                object,
                Record.fromIterableWith(crashing.length === 0 ? [] : [...crashing, 'properties'], (field) => [field, { get: crash, set: crash }]),
            );
            const properties = yield* new InDesignObject({ object }).properties();
            assert.deepInclude(properties, harmless);
            assert.doesNotHaveAnyKeys(properties, ['none', ...crashing]);
            assert.isEmpty(crash.mock.calls);
        }),
    );

    suite.effect(
        'refuses to write a field of a shadow setting InDesign crashes on, and writes none of the others',
        Effect.fnUntraced(function* () {
            const crash = vi.fn<(value: unknown) => void>();
            const setting = FakeInDesign.domObject('FindChangeDropShadowSetting', '/findObjectPreferences/dropShadowSettings', { opacity: 35, distance: 0 });
            Object.defineProperty(setting, 'distance', { get: () => 0, set: crash });
            assert.include(yield* Effect.flip(new InDesignObject({ object: setting }).write({ opacity: 50, distance: 3 })), { _tag: 'ObjectModelError' });
            assert.deepStrictEqual([setting.opacity, crash.mock.calls], [35, []]);
        }),
    );

    suite.effect(
        'decodes a member name to its enumerator, and refuses a name the enumeration lacks',
        Effect.fnUntraced(function* () {
            const host = yield* InDesign;
            const object = new InDesignObject({ object: FakeInDesign.domObject('Text', '/text[0]', {}) });
            const decode = (name: string) => object.decode(name, ['DigitsTypeOptions']);
            assert.deepStrictEqual(yield* decode('FARSI_DIGITS'), host.DigitsTypeOptions.FARSI_DIGITS);
            assert.include(yield* decode('ROMAN_DIGITS').pipe(Effect.asVoid, Effect.flip), { _tag: 'SearchError', subject: 'DigitsTypeOptions member' });
        }),
    );

    suite.effect(
        'finds a frame by its name where a group of the document holds it, and offers the frames there are for a name none has',
        Effect.fnUntraced(function* () {
            const document = FakeInDesign.domObject('Document', '/document[0]', { createTOC: () => undefined });
            const inGroup = FakeInDesign.domObject('TextFrame', '/document[0]/group[0]/textFrame[0]', { name: 'Caption', parent: document });
            Object.defineProperty(document, 'selection', {
                get: () => {
                    throw new Error('no window');
                },
            });
            Object.assign(document, { selectedPageItems: [], allPageItems: [FakeInDesign.domObject('Group', '/document[0]/group[0]', { name: 'Caption' }), inGroup], textFrames: { constructorName: 'TextFrames', length: 0, everyItem: () => ({ getElements: () => [] }) } });
            const frame = new InDesignObject({ object: FakeInDesign.domObject('TextFrame', '/document[0]/textFrame[0]', { parent: document }) });
            assert.strictEqual(yield* frame.decode('Caption', ['TextFrame']), inGroup);
            assert.deepStrictEqual((yield* frame.decode('Legend', ['TextFrame']).pipe(Effect.asVoid, Effect.flip)).candidates, ['/document[0]/group[0]/textFrame[0]']);
        }),
    );

    suite.effect(
        'plans nested writes without applying them, then applies each under its dotted field path',
        Effect.fnUntraced(function* () {
            const ink = FakeInDesign.domObject('Layer', '/document[0]/layer[0]', { name: 'Ink' });
            const document = FakeInDesign.domObject('Document', '/document[0]', { label: '', activeLayer: ink });
            const plan = yield* new InDesignObject({ object: document }).prepare({ label: 'proof', activeLayer: { name: 'Line art' } });
            assert.deepStrictEqual([document.label, ink.name], ['', 'Ink']);
            assert.sameMembers([...(yield* plan)], ['label', 'activeLayer.name']);
            assert.deepStrictEqual([document.label, ink.name], ['proof', 'Line art']);
        }),
    );

    suite.effect(
        'refuses every field the object lacks at once, and writes none of the fields it holds',
        Effect.fnUntraced(function* () {
            const page = FakeInDesign.domObject('Page', '/page[0]', { label: 'before' });
            const exit = yield* Effect.exit(new InDesignObject({ object: page }).write({ missingA: 1, label: 'after', missingB: 2 }));
            assert.sameMembers(Exit.match(exit, { onSuccess: () => [], onFailure: (cause) => cause.reasons.filter(Cause.isFailReason).map(({ error }) => (error._tag === 'SearchError' ? error.query : error._tag)) }), ['missingA', 'missingB']);
            assert.strictEqual(page.label, 'before');
        }),
    );

    suite.effect('lists the objects above one without itself, and finds the document an object or the document itself sits in', () =>
        Effect.sync(() => {
            const app = FakeInDesign.domObject('Application', '/', { menuActions: {} });
            const document = FakeInDesign.domObject('Document', '/document[0]', { createTOC: () => undefined, parent: app });
            const spread = FakeInDesign.domObject('Spread', '/document[0]/spread[0]', { spreadHidden: false, parent: document });
            const page = new InDesignObject({ object: FakeInDesign.domObject('Page', '/document[0]/page[0]', { documentOffset: 0, parent: spread }) });
            assert.deepStrictEqual(page.ancestors(), [spread, document]);
            assert.deepStrictEqual([page.document, new InDesignObject({ object: document }).document], [Option.some(document), Option.some(document)]);
        }),
    );
});
