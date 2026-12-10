import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Cause, Effect, Exit, Option, Result, Schema } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/host';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { collection, dom, hosted, object, requested } = Host;
const { InDesign } = await import('@rasm/indesign/scripting/application');
const { Properties } = await import('@rasm/indesign/scripting/properties');

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { kind: 'FindChangeDropShadowSetting', field: 'angle', access: 'read', blocked: true },
    { kind: 'FindChangeInnerShadowSetting', field: 'distance', access: 'write', blocked: true },
    { kind: 'FindChangeDropShadowSetting', field: 'xOffset', access: 'write', blocked: true },
    { kind: 'FindChangeInnerShadowSetting', field: 'yOffset', access: 'read', blocked: true },
    { kind: 'FindChangeDropShadowSetting', field: 'properties', access: 'write', blocked: true },
    { kind: 'FindChangeInnerShadowSetting', field: 'opacity', access: 'read', blocked: false },
    { kind: 'DropShadowSetting', field: 'angle', access: 'read', blocked: false },
] as const)('guard for $kind.$field access=$access: $blocked', ({ kind, field, access, blocked }) => {
    assert.strictEqual(Option.isSome(Properties.unavailable(object(kind, '/', {}), field, access)), blocked);
});

it.each([
    { kind: 'EventListener', field: 'handler', access: 'read', blocked: true },
    { kind: 'EventListener', field: 'properties', access: 'read', blocked: true },
    { kind: 'EventListener', field: 'handler', access: 'write', blocked: false },
    { kind: 'EventListener', field: 'eventType', access: 'read', blocked: false },
] as const)('guard for $kind.$field access=$access: $blocked', ({ kind, field, access, blocked }) => {
    const target = object(kind, '/', { handler: () => undefined });
    assert.strictEqual(Option.isSome(Properties.unavailable(target, field, access)), blocked);
});

it.each([
    { id: 26_995, field: 'enabled', access: 'read', blocked: false },
    { id: 26_996, field: 'enabled', access: 'read', blocked: true },
    { id: 27_015, field: 'checked', access: 'read', blocked: true },
    { id: 27_016, field: 'properties', access: 'read', blocked: false },
    { id: 27_005, field: 'properties', access: 'read', blocked: true },
    { id: 27_005, field: 'checked', access: 'write', blocked: false },
    { id: 27_005, field: 'name', access: 'read', blocked: false },
] as const)('style set guard for menu action $id.$field access=$access: $blocked', ({ id, field, access, blocked }) => {
    assert.strictEqual(Option.isSome(Properties.unavailable(object('MenuAction', '/', { id, invoke: () => undefined }), field, access)), blocked);
});

it('encodes reference objects and native collections, preserving validity but not a stale name', () => {
    const page = dom('Page', '/document[0]/page[@id=4]', { name: '4' });
    const stale = dom('Page', '/document[0]/page[@id=9]', { name: 'old', isValid: false });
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
        {
            page: { type: 'Page', specifier: '/document[0]/page[@id=4]', name: '4', valid: true },
            stale: { type: 'Page', specifier: '/document[0]/page[@id=9]', valid: false },
            pages: { type: 'Pages', specifier: '/document[0]/page', length: 2 },
            sizes: { w: 12, h: 18 },
            tags: ['a', 'b'],
        },
    );
});

it.effect('picks nested declared fields from a collection, omitting absent and refused optional reads', () => {
    const source = object('Document', '/document[0]', {
        name: 'Draft',
        pages: collection([
            { label: 'A', hidden: true },
            { label: 'B', hidden: false },
        ]),
        get refused() {
            throw new Error('unavailable');
        },
        unlisted: 'not requested',
    });
    const shape = Schema.Struct({ name: Schema.String, pages: Schema.Array(Schema.Struct({ label: Schema.String })), refused: Schema.optionalKey(Schema.String), supplied: Schema.Int });
    return Effect.gen(function* () {
        assert.deepStrictEqual(yield* Properties.pick(shape, source, () => ({ supplied: 42 })), { name: 'Draft', pages: [{ label: 'A' }, { label: 'B' }], supplied: 42 });
    });
});

it.effect('uses the native properties snapshot where safe', () =>
    hosted(
        Effect.gen(function* () {
            assert.deepStrictEqual(yield* Properties.all(object('Page', '/page[0]', { properties: { name: 'A', documentOffset: 7 } })), { name: 'A', documentOffset: 7 });
        }),
    ),
);

it.effect('reads safe declared fields singly rather than touching blocked shadow settings', () => {
    const forbidden = vi.fn<() => never>(() => {
        throw new Error('would crash');
    });
    const source = object('FindChangeDropShadowSetting', '/findObjectPreferences/dropShadowSettings', {
        opacity: 35,
        get properties() {
            return forbidden();
        },
        get angle() {
            return forbidden();
        },
    });
    return hosted(
        Effect.gen(function* () {
            const held = yield* Properties.all(source);
            assert.propertyVal(held, 'opacity', 35);
            assert.notProperty(held, 'angle');
            assert.notProperty(held, 'properties');
            assert.strictEqual(forbidden.mock.calls.length, 0);
        }),
    );
});

it.effect('resolves named enumeration members to the native objects and refuses unknown members', () =>
    hosted(
        Effect.gen(function* () {
            const host = yield* InDesign;
            const decoded = yield* Properties.decode({}, ['DigitsTypeOptions'])('FARSI_DIGITS');
            assert.strictEqual(decoded, host.DigitsTypeOptions.FARSI_DIGITS);
            const outcome = yield* Effect.result(Properties.decode({}, ['DigitsTypeOptions'])('NOT_A_MEMBER'));
            assertTrue(Result.isFailure(outcome));
            assert.include(outcome.failure, { _tag: 'SearchError', subject: 'DigitsTypeOptions member' });
        }),
    ),
);

it.effect('plans nested writes without mutation, then applies them under dotted field paths', () => {
    const nested = dom('Page', '/page[0]', { name: 'before' });
    const target = object('Document', '/document[0]', { modified: false, page: nested });
    return hosted(
        Effect.gen(function* () {
            const plan = yield* Properties.write(target, { modified: true, page: { name: 'after' } });
            assert.deepStrictEqual([Reflect.get(target, 'modified'), nested.name], [false, 'before']);
            assert.sameMembers([...(yield* plan)], ['modified', 'page.name']);
            assert.deepStrictEqual([Reflect.get(target, 'modified'), nested.name], [true, 'after']);
        }),
    );
});

it.effect('accumulates write errors for independent missing fields without applying any valid field', () => {
    const target = object('Page', '/page[0]', { name: 'before' });
    return hosted(
        Effect.gen(function* () {
            const failed = yield* Effect.exit(Properties.write(target, { missingA: 1, name: 'after', missingB: 2 }));
            assertTrue(Exit.isFailure(failed));
            assert.sameMembers(
                failed.cause.reasons.filter(Cause.isFailReason).map(({ error }) => (error._tag === 'SearchError' ? Option.getOrUndefined(error.query) : error._tag)),
                ['missingA', 'missingB'],
            );
            assert.strictEqual(Reflect.get(target, 'name'), 'before');
        }),
    );
});

it.effect('rejects ID resolution of a native object with the wrong specifier kind', () => {
    const wrong = dom('Spread', '/document[@id=1]/spread[@id=7]', { spreadHidden: false });
    return hosted(
        Effect.gen(function* () {
            const error = yield* Effect.flip(InDesign.resolve(requested('/document[@id=1]/page[@id=7]')));
            assert.include(error, { _tag: 'SearchError', subject: 'object' });
            assert.deepStrictEqual(error.query, Option.some('/document[@id=1]/page[@id=7]'));
        }),
        { doScript: () => wrong },
    );
});

it.effect('resolves an exact id kind to its object rather than wrapping it as a collection', () => {
    const page = object('Page', '/document[@id=1]/page[@id=7]', { name: '7' });
    return hosted(
        Effect.gen(function* () {
            assert.strictEqual(yield* InDesign.resolve(requested('/document[@id=1]/page[@id=7]')), page);
        }),
        { doScript: () => page },
    );
});

it.effect('falls back to enumerating a collection on its parent when an unselected child path fails', () => {
    const pages = [object('Page', '/document[@id=1]/page[0]', {}), object('Page', '/document[@id=1]/page[1]', {})];
    const doc = dom('Document', '/document[@id=1]', { pages: { everyItem: () => ({ toSpecifier: () => '/document[@id=1]/page', getElements: () => pages }) } });
    return hosted(
        Effect.gen(function* () {
            assert.deepStrictEqual(yield* InDesign.resolve(requested('/document[@id=1]/page')), pages);
        }),
        { doScript: (_: unknown, __: unknown, [path]: readonly string[]) => (path === '/document[@id=1]' ? doc : undefined) },
    );
});

it.effect('refuses an unresolved range instead of resolving its parent or sibling collection', () => {
    const calls = vi.fn<() => undefined>(() => undefined);
    const path = '(/document[0]/page[0] to /document[0]/page[1])';
    return hosted(
        Effect.gen(function* () {
            const failure = yield* Effect.flip(InDesign.resolve(requested(path)));
            assert.include(failure, { _tag: 'SearchError', subject: 'range' });
            assert.strictEqual(calls.mock.calls.length, 1);
        }),
        { doScript: calls },
    );
});

it.effect('closes only documents opened by a failed undo step without saving', () => {
    const existing = [4, 11];
    const close = vi.fn<(id: number, mode: unknown) => void>();
    const documents = { everyItem: () => ({ id: [...existing] }), itemByID: (id: number) => ({ close: (mode: unknown) => close(id, mode) }) };
    return hosted(
        Effect.gen(function* () {
            const failure = yield* Effect.flip(
                InDesign.commit(
                    'Change layout',
                    Effect.sync(() => {
                        existing.push(16, 23);
                    }).pipe(Effect.andThen(Effect.fail('refused'))),
                ),
            );
            assert.strictEqual(failure, 'refused');
            const { SaveOptions } = yield* InDesign;
            assert.deepStrictEqual(close.mock.calls, [
                [16, SaveOptions.NO],
                [23, SaveOptions.NO],
            ]);
        }),
        { documents },
    );
});

it.effect('removes a stale named listener once and deduplicates subscriptions for the same target and event', () => {
    const remove = vi.fn<() => void>();
    const lookup = vi.fn<(name: string) => { readonly isValid: boolean; readonly remove: typeof remove }>(() => ({ isValid: true, remove }));
    const add = vi.fn<(type: string, listener: unknown, captures: boolean, options: { readonly name: string }) => void>();
    const target = dom('Document', '/document[@id=7]', { createTOC: () => undefined, eventListeners: { itemByName: lookup, add } });
    return hosted(
        Effect.gen(function* () {
            const host = yield* InDesign;
            const document = Option.liftPredicate(target, InDesign.document).pipe(Option.getOrThrowWith(() => new Error('invalid document fixture')));
            host.listen(document, 'afterOpen', 'testPlugin');
            host.listen(document, 'afterOpen', 'testPlugin');
            host.listen(document, 'afterClose', 'testPlugin');
            assert.deepStrictEqual(lookup.mock.calls, [['testPlugin:afterOpen'], ['testPlugin:afterClose']]);
            assert.strictEqual(remove.mock.calls.length, 2);
            assert.deepStrictEqual(
                add.mock.calls.map(([type, , captures, options]) => [type, captures, options]),
                [
                    ['afterOpen', false, { name: 'testPlugin:afterOpen' }],
                    ['afterClose', false, { name: 'testPlugin:afterClose' }],
                ],
            );
        }),
    );
});
