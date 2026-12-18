import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { Cause, Effect, Exit, Function, Option, Result, Schema } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { collection, dom, hosted, object } = Host;
const { InDesign } = await import('@rasm/indesign/scripting/application');
const { Properties } = await import('@rasm/indesign/scripting/properties');

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { kind: 'FindChangeInnerShadowSetting', properties: {}, field: 'distance', access: 'write', blocked: true },
    { kind: 'FindChangeDropShadowSetting', properties: {}, field: 'xOffset', access: 'write', blocked: true },
    { kind: 'FindChangeInnerShadowSetting', properties: {}, field: 'yOffset', access: 'read', blocked: true },
    { kind: 'FindChangeInnerShadowSetting', properties: {}, field: 'opacity', access: 'read', blocked: false },
    { kind: 'EventListener', properties: { handler: Function.constUndefined }, field: 'handler', access: 'read', blocked: true },
    { kind: 'EventListener', properties: { handler: Function.constUndefined }, field: 'properties', access: 'read', blocked: true },
    { kind: 'EventListener', properties: { handler: Function.constUndefined }, field: 'handler', access: 'write', blocked: false },
    { kind: 'MenuAction', properties: { id: 26_995, invoke: Function.constUndefined }, field: 'enabled', access: 'read', blocked: false },
    { kind: 'MenuAction', properties: { id: 26_996, invoke: Function.constUndefined }, field: 'enabled', access: 'read', blocked: true },
    { kind: 'MenuAction', properties: { id: 27_015, invoke: Function.constUndefined }, field: 'properties', access: 'read', blocked: true },
    { kind: 'MenuAction', properties: { id: 27_016, invoke: Function.constUndefined }, field: 'properties', access: 'read', blocked: false },
] as const)('guards $kind $properties field $field for access=$access: $blocked', ({ kind, properties, field, access, blocked }) => {
    assert.strictEqual(Option.isSome(Properties.unavailable(object(kind, '/', properties), field, access)), blocked);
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
        { page: { type: 'Page', specifier: '/document[0]/page[@id=4]', name: '4', valid: true }, stale: { type: 'Page', specifier: '/document[0]/page[@id=9]', valid: false }, pages: { type: 'Pages', specifier: '/document[0]/page', length: 2 }, sizes: { w: 12, h: 18 }, tags: ['a', 'b'] },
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
