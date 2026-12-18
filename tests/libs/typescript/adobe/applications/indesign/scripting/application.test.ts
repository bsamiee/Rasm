import { assert, it } from '@effect/vitest';
import { Array, Effect, MutableRef, Option } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { dom, hosted, object, requested } = Host;
const { InDesign } = await import('@rasm/indesign/scripting/application');

// --- [COMPOSITION] ---------------------------------------------------------------------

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
    const existing = MutableRef.make<readonly number[]>([4, 11]);
    const close = vi.fn<(id: number, mode: unknown) => void>();
    const documents = { everyItem: () => ({ id: MutableRef.get(existing) }), itemByID: (id: number) => ({ close: (mode: unknown) => close(id, mode) }) };
    return hosted(
        Effect.gen(function* () {
            const failure = yield* Effect.flip(InDesign.commit('Change layout', Effect.sync(() => MutableRef.update(existing, Array.appendAll([16, 23]))).pipe(Effect.andThen(Effect.fail('refused')))));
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
            yield* host.listen(document, 'afterOpen', 'testPlugin');
            yield* host.listen(document, 'afterOpen', 'testPlugin');
            yield* host.listen(document, 'afterClose', 'testPlugin');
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
