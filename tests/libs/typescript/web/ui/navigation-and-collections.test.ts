import { assert, it } from '@effect/vitest';
import { ActionMenu } from '@rasm/web-ui/collection/action-menu';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { Listbox } from '@rasm/web-ui/collection/listbox';
import { Reorderable } from '@rasm/web-ui/collection/reorderable';
import { Carousel } from '@rasm/web-ui/interaction/carousel';
import { SpatialNavigation } from '@rasm/web-ui/interaction/spatial-navigation';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { Messages } from '@rasm/web-ui/messages';
import { SectionNav } from '@rasm/web-ui/navigation/section-nav';
import { Chunk, Deferred, Effect, Exit, Fiber, Option, Ref, Schema, Stream } from 'effect';
import { TestClock } from 'effect/testing';
import { Html } from 'effect/ui/html';
import { HtmlLocator, HtmlPlay, HtmlScene } from 'effect/ui/html/testing';
import { Locator, Story, TestHost } from 'effect/ui/testing';
import { describe, vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const frameHost = vi.hoisted(() => {
    const callbacks = new Map<number, FrameRequestCallback>();
    const request = (cb: FrameRequestCallback): number => {
        const id = callbacks.size + 1;
        callbacks.set(id, cb);
        return id;
    };
    if (!('requestAnimationFrame' in globalThis)) {
        vi.stubGlobal('requestAnimationFrame', request);
    }
    return {
        flush: () => {
            const entries = [...callbacks.entries()];
            callbacks.clear();
            return entries.map(([, cb]) => cb(performance.now()));
        },
    };
});

const viewOptions = Viewport.Options.make({ step: 2, wheel: 0.01, bounds: { minimum: 0.5, maximum: 3 }, keys: true });

const menuItems = [
    { value: 17, label: 'Duplicate', disabled: true },
    { value: 26, label: 'Rename', shortcut: 'R' },
    { value: 81, label: 'Archive', tone: 'danger' as const },
] as const;

const listOptions = [
    { value: 7, label: 'Amber', disabled: true },
    { value: 15, label: 'Birch' },
    { value: 27, label: 'Beech', disabled: true },
    { value: 38, label: 'Cedar', description: 'Evergreen' },
    { value: 46, label: 'Chestnut' },
] as const;

const List = Listbox.of(Schema.Int);
const Menu = ActionMenu.of(Schema.Int);
const Strip = FocusStrip.of(Schema.String);
const Reorder = Reorderable.of({ item: Schema.String, key: (item) => item, label: (item) => item });
const rows = ['A', 'B', 'C', 'D', 'E'];
const stripLayout = FocusStrip.Layout.make({ heroWidth: 160, neighborScale: 0.8, heroGap: 12, outerGap: 8, mode: 'spatial-anchor', slots: 3 });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('listbox, focus strip, and action menu', () => {
    it.effect(
        'skips disabled choices in both directions and activates the highlighted typed value',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(List, { label: 'Species', items: listOptions });
            const list = HtmlLocator.role('listbox', { name: 'Species' });
            yield* play.focus(list);
            yield* play.expect(HtmlLocator.role('option', { name: 'Birch' })).toHaveAttribute('aria-selected', 'true');
            yield* play.keydown(list, 'ArrowDown');
            const cedar = HtmlLocator.role('option', { name: 'Cedar' });
            yield* play.expect(cedar).toHaveAttributes({ 'aria-selected': 'true' });
            const selected = play.root.get(cedar);
            assert.isTrue(selected._tag === 'Element');
            const id = yield* Effect.fromNullishOr(selected.attrs?.['id']);
            const description = yield* Effect.fromNullishOr(selected.attrs?.['aria-describedby']);
            yield* play.expect(list).toHaveAttribute('aria-activedescendant', id);
            yield* play.expect(Locator.attr('id', description)).toHaveText('Evergreen');
            yield* play.keydown(list, 'ArrowUp');
            yield* play.keydown(list, 'Enter');
            assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Activated', value: 15 }]);
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'resolves multi-character typeahead and resets it on the test clock',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(List, { label: 'Species', items: listOptions });
            const list = HtmlLocator.role('listbox', { name: 'Species' });
            yield* play.focus(list);
            yield* play.keydown(list, 'c');
            yield* play.keydown(list, 'h');
            yield* play.expect(HtmlLocator.role('option', { name: 'Chestnut' })).toHaveAttribute('aria-selected', 'true');
            yield* TestClock.adjust('2 seconds');
            yield* play.keydown(list, 'b');
            yield* play.expect(HtmlLocator.role('option', { name: 'Birch' })).toHaveAttribute('aria-selected', 'true');
            yield* play.keydown(list, 'Enter');
            assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Activated', value: 15 }]);
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'leaves a fully disabled list without an active descendant or activation',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(List, { label: 'Species', items: [{ value: 7, label: 'Amber', disabled: true }] });
            const list = HtmlLocator.role('listbox', { name: 'Species' });
            yield* play.focus(list);
            yield* play.keydown(list, 'ArrowDown');
            yield* play.keydown(list, 'Enter');
            yield* play.expect(list).toHaveAttribute('aria-activedescendant', false);
            yield* play.expect(HtmlLocator.role('option', { name: 'Amber' })).toHaveAttributes({ 'aria-disabled': 'true', 'aria-selected': 'false' });
            assert.deepStrictEqual(play.root.emitted, []);
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'opens a named action menu with shortcuts and danger tone, marks disabled rows and emits the typed selected value',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Menu, { label: 'Actions', ariaLabel: 'Drawing actions', items: menuItems });
            const trigger = HtmlLocator.role('button', { name: 'Drawing actions' });
            yield* play.expect(Locator.attr('data-overlay-anchor')).toExist();
            yield* play.click(trigger);
            yield* play.expect(trigger).toHaveAttribute('aria-expanded', 'true');
            yield* play.expect(HtmlLocator.role('menuitem', { name: 'Duplicate' })).toHaveAttribute('aria-disabled', 'true');
            yield* play.expect(Locator.tag('kbd')).toHaveText('R');
            yield* play.expect(HtmlLocator.role('menuitem', { name: 'Archive' })).toHaveAttribute('data-tone', 'danger');
            yield* play.fire(HtmlLocator.role('menuitem', { name: 'Duplicate' }), 'click');
            assert.deepStrictEqual(play.root.emitted, []);
            yield* play.expect(trigger).toHaveAttribute('aria-expanded', 'true');
            yield* play.click(HtmlLocator.role('menuitem', { name: 'Archive' }));
            yield* play.expect(trigger).toHaveAttribute('aria-expanded', 'false');
            assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Picked', value: 81 }]);
        }, Effect.provide(TestHost.layer())),
    );

    it.effect(
        'disables the menu trigger when nothing can be chosen',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(Menu, { label: 'Actions', items: [{ value: 17, label: 'Duplicate', disabled: true }] });
            yield* play.expect(HtmlLocator.role('button', { name: 'Actions' })).toBeDisabled();
            yield* play.expect(HtmlLocator.role('menu')).toBeAbsent();
        }, Effect.provide(TestHost.layer())),
    );

    it('renders windowed focus strip items with overflow counts and emits selection and activation', () => {
        const stripItems = rows.map((id) => ({ id, value: id, label: `Tab ${id}` }));
        const scene = HtmlScene.start(
            Strip,
            { items: stripItems, label: 'Open tabs', layout: stripLayout },
            {
                elements: Html.vocabulary,
                view: (p, h) =>
                    p.root(h.div).children(
                        p.overflowStart(h.button).children(`${p.window.beforeCount}`),
                        p.items.map((entry) => p.item(h.div.key(entry.id), entry).children(entry.label)),
                        p.overflowEnd(h.button).children(`${p.window.afterCount}`),
                    ),
            },
        );
        scene.expect(Locator.attr('data-focus-strip')).toHaveAttribute('data-overflow-end', '2');
        scene.expect(Locator.attr('data-focus-strip-overflow', 'start')).toBeDisabled();
        scene.expect(Locator.attr('data-focus-strip-overflow', 'end')).toBeDisabled(false);
        assert.lengthOf(scene.current.all(HtmlLocator.role('option')), 3);
        const listbox = HtmlLocator.role('listbox', { name: 'Open tabs' });
        scene.keydown(listbox, 'ArrowRight').emitted({ _tag: 'SelectionChanged', id: Option.some('B'), index: 1 });
        scene.keydown(listbox, 'End').emitted({ _tag: 'SelectionChanged', id: Option.some('E'), index: 4 }, { _tag: 'WindowChanged', start: 2, end: 5, beforeCount: 2, afterCount: 0 });
        scene.keydown(listbox, 'Home').emitted({ _tag: 'SelectionChanged', id: Option.some('A'), index: 0 }, { _tag: 'WindowChanged', start: 0, end: 3, beforeCount: 0, afterCount: 2 });
        scene.keydown(listbox, 'Enter').emitted({ _tag: 'Activated', id: 'A', value: 'A', index: 0 });
    });

    it('arms focus strip pointer selection only after genuine movement and locks on keyboard step', () => {
        const stripItems = rows.map((id) => ({ id, value: id, label: `Tab ${id}` }));
        const scene = HtmlScene.start(
            Strip,
            { items: stripItems, label: 'Open tabs', layout: stripLayout },
            {
                elements: Html.vocabulary,
                view: (p, h) => p.root(h.div).children(p.items.map((entry) => p.item(h.div.key(entry.id), entry).children(entry.label))),
            },
        );
        const listbox = HtmlLocator.role('listbox', { name: 'Open tabs' });
        const tabB = HtmlLocator.role('option', { name: 'Tab B' });
        const tabC = HtmlLocator.role('option', { name: 'Tab C' });
        scene.fire(tabB, 'pointerenter');
        assert.deepStrictEqual(scene.current.emitted, []);
        scene.fire(listbox, 'pointermove', { x: 10, y: 20 });
        scene.fire(listbox, 'pointermove', { x: 10, y: 20 });
        scene.fire(tabB, 'pointerenter');
        assert.deepStrictEqual(scene.current.emitted, []);
        scene.fire(listbox, 'pointermove', { x: 18, y: 20 });
        scene.fire(tabB, 'pointerenter').emitted({ _tag: 'SelectionChanged', id: Option.some('B'), index: 1 });
        scene.keydown(listbox, 'ArrowLeft').emitted({ _tag: 'SelectionChanged', id: Option.some('A'), index: 0 });
        scene.fire(tabC, 'pointerenter');
        assert.deepStrictEqual(scene.current.emitted, []);
    });
});

describe('reordering and roving focus', () => {
    it.effect(
        'moves disjoint selections as one contiguous stable block',
        Effect.fnUntraced(function* () {
            const story = yield* Story.make(Reorder, { items: rows, role: 'list', label: 'Sheets' });
            story.send({ _tag: 'Selected', keys: ['D'] }).emitted({ _tag: 'Toggled', selected: ['D'] });
            story.send({ _tag: 'Selected', keys: ['D', 'B'] }).emitted({ _tag: 'Toggled', selected: ['B', 'D'] });
            story.send({ _tag: 'Moved', at: 2 }).emitted({ _tag: 'Reordered', items: ['A', 'C', 'B', 'D', 'E'] });
            story.send({ _tag: 'Reordered', from: 2, to: 0 }).emitted({ _tag: 'Reordered', items: ['C', 'A', 'B', 'D', 'E'] });
            story.send({ _tag: 'Reordered', from: 3, to: 0 }).emitted({ _tag: 'Reordered', items: ['B', 'D', 'A', 'C', 'E'] });
            story.send({ _tag: 'Selected', keys: ['D'] }).emitted({ _tag: 'Toggled', selected: ['D'] });
            assert.deepStrictEqual(story.current.model.selected, ['D']);
        }),
    );

    it('localizes horizontal movement and only offers insertion positions after removing the selection', () => {
        const scene = HtmlScene.start(
            Reorder,
            { items: rows, role: 'list', label: 'Sheets', orientation: 'horizontal' },
            {
                elements: Html.vocabulary,
                view: (p, h) =>
                    h.div(
                        p.list(h.div).children(rows.map((item) => p.row({ element: h.div.key(item), item }).children(p.select(h, { item, view: (checkbox) => checkbox.root(h.button) })))),
                        p.actions(h.div).children(p.move(h.button, 'earlier'), p.move(h.button, 'later'), p.moveTo(h.select).children(p.positions.map((at) => p.position(h.option.key(`${at}`), at)))),
                    ),
            },
        )
            .given({ selected: ['A', 'C'], moved: Option.none(), focused: Option.none() })
            .shared(Messages.Locale, new Intl.Locale('ar'));
        scene.expect(HtmlLocator.role('checkbox', { name: 'تحديد A' })).toHaveAttribute('aria-checked', 'true');
        scene.expect(HtmlLocator.role('button', { name: 'نقل لليمين' })).toExist();
        scene.expect(HtmlLocator.role('button', { name: 'نقل لليسار' })).toExist();
        assert.lengthOf(scene.current.all(HtmlLocator.role('option')), 4);
    });

    it.each([
        { focus: 'item', item: '0', widget: '-1', key: 'ArrowRight', consumed: true },
        { focus: 'item', item: '0', widget: '-1', key: 'Enter', consumed: true },
        { focus: 'cell', item: '0', widget: '-1', key: 'Enter', consumed: true },
        { focus: 'widget', item: '-1', widget: '0', key: 'ArrowRight', consumed: true },
        { focus: 'entered', item: '-1', widget: '0', key: 'Escape', consumed: true },
        { focus: 'within', item: '-1', widget: '0', key: 'ArrowRight', consumed: false },
    ] as const)('keeps one roving tab stop and handles navigation keys in $focus focus mode', ({ focus, item, widget, key, consumed }) => {
        const scene = HtmlScene.start(
            SpatialNavigation,
            { focused: 1 },
            {
                elements: Html.vocabulary,
                view: (p, h) =>
                    p.grid(h.div).children(
                        [0, 1].map((index) =>
                            p
                                .item(h.div.key(`${index}`), index)
                                .attr('id', `cell-${index}`)
                                .children(p.widget(h.button, index).children(`Edit ${index}`)),
                        ),
                    ),
            },
        ).given({ focused: 1, focus });
        scene.expect(Locator.attr('id', 'cell-1')).toHaveAttribute('tabindex', item);
        scene.expect(HtmlLocator.role('button', { name: 'Edit 1' })).toHaveAttribute('tabindex', widget);
        scene.expect(Locator.attr('id', 'cell-0')).toHaveAttribute('tabindex', '-1');
        scene.expect(HtmlLocator.role('button', { name: 'Edit 0' })).toHaveAttribute('tabindex', '-1');
        assert.lengthOf(scene.current.all(Locator.attr('tabindex', '0')), 1);
        scene.keydown(Locator.attr('id', 'cell-1'), key);
        assert.strictEqual(scene.current.defaultPrevented, consumed);
    });

    it.effect(
        'emits focus index changes once rather than emitting on crossing into a widget in the same cell',
        Effect.fnUntraced(function* () {
            const story = yield* Story.make(SpatialNavigation, { focused: 0 });
            story.given({ focused: 0, focus: 'cell' });
            story.send({ _tag: 'Rested', index: 0, focus: 'entered' }).expectNone();
            assert.deepStrictEqual(story.current.emitted, []);
            story.send({ _tag: 'Rested', index: 1, focus: 'item' }).emitted({ _tag: 'Moved', index: 1 });
            assert.deepStrictEqual(story.current.model, { focused: 1, focus: 'item' });
        }),
    );
});

describe('viewport, carousel and section state', () => {
    it.effect(
        'preserves the content point under an off-centre zoom and bounds translation by measured room',
        Effect.fnUntraced(function* () {
            const story = yield* Story.make(Viewport, viewOptions);
            story.send(Viewport.Action.Measured({ box: 'frame', size: { width: 100, height: 80 } }));
            story.send(Viewport.Action.Measured({ box: 'content', size: { width: 200, height: 140 } }));
            const transitions = [
                { action: Viewport.Action.Scale({ factor: 2, origin: { x: 75, y: 25 } }), expected: [2, -25, 15] as const },
                { action: Viewport.Action.Pan({ delta: { x: 500, y: -500 } }), expected: [2, 150, -100] as const },
                { action: Viewport.Action.Scale({ factor: 10, origin: { x: 50, y: 40 } }), expected: [3, 225, -150] as const },
                { action: Viewport.Action.Measured({ box: 'frame', size: { width: 1000, height: 1000 } }), expected: [3, 0, 0] as const },
                { action: Viewport.Action.Scale({ factor: 0.01, origin: { x: 500, y: 500 } }), expected: [0.5, 0, 0] as const },
                { action: Viewport.Action.Reset(), expected: [1, 0, 0] as const },
            ];
            const trace = transitions.map(({ action, expected }) => {
                const { scale, x, y } = story.send(action).emitted(Viewport.Events.Changed({ scale: expected[0], x: expected[1], y: expected[2] })).current.model;
                return [scale, x + 0, y + 0] as const;
            });
            assert.deepStrictEqual(
                trace,
                transitions.map(({ expected }) => expected),
            );
        }),
    );

    it('renders the transformed surface and exposes keyboard zoom controls with an associated frame', () => {
        const scene = HtmlScene.start(Viewport, viewOptions, {
            elements: Html.vocabulary,
            view: (p, h) => h.div(p.frame(h.div).children(p.surface(h.div)), p.toolbar(h.div).children(p.zoomIn(h.button).children('Zoom in'), p.zoomOut(h.button).children('Zoom out'), p.reset(h.button).children('Reset'))),
        }).given({ scale: 2, x: -40, y: 15, frame: { width: 100, height: 80 }, content: { width: 200, height: 140 } });
        scene.expect(Locator.attr('data-viewport')).toHaveAttributes({ tabindex: '0', 'data-pannable': '' });
        scene.expect(Locator.attr('data-viewport-surface')).toHaveStyle({ transform: 'translate3d(-40px, 15px, 0) scale(2)' });
        scene.expect(HtmlLocator.role('toolbar', { name: 'Zoom' })).toExist();
        const frameId = Schema.decodeUnknownSync(Schema.NonEmptyString)(scene.current.get(Locator.attr('data-viewport')).attrs?.['id']);
        assert.lengthOf(scene.current.all(Locator.attr('id', frameId)), 1);
        scene.expect(HtmlLocator.role('button', { name: 'Zoom out' })).toHaveAttributes({ 'aria-controls': frameId, tabindex: '0' });
        scene.expect(HtmlLocator.role('button', { name: 'Zoom in' })).toHaveAttributes({ 'aria-controls': frameId, tabindex: '-1' });
        scene.expect(HtmlLocator.role('button', { name: 'Reset' })).toHaveAttributes({ 'aria-controls': frameId, tabindex: '-1' });
    });

    it.live(
        'emits exactly one Scale action per ctrl+wheel zoom gesture without double-scaling',
        Effect.fnUntraced(function* () {
            const wheelReady = yield* Deferred.make<void>();
            const rawTarget = new EventTarget();
            const target = Object.assign(rawTarget, {
                addEventListener: (type: string, listener: EventListenerOrEventListenerObject | null, options?: boolean | AddEventListenerOptions) => {
                    EventTarget.prototype.addEventListener.call(rawTarget, type, listener, options);
                    if (type === 'wheel') {
                        Deferred.doneUnsafe(wheelReady, Exit.void);
                    }
                },
                getBoundingClientRect: () => ({ left: 10, top: 20, right: 210, bottom: 180, width: 200, height: 160, x: 10, y: 20, toJSON: () => ({}) }),
                offsetWidth: 200,
                offsetHeight: 160,
                ownerDocument: { defaultView: null },
            });
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    vi.stubGlobal('document', { createElement: () => target });
                }),
                () =>
                    Effect.sync(() => {
                        vi.unstubAllGlobals();
                    }),
            );
            const node = document.createElement('div');
            const previews = yield* Ref.make(Chunk.empty<Option.Option<typeof Viewport.Action.Type>>());
            const emitted = yield* Ref.make(Chunk.empty<typeof Viewport.Action.Type>());
            const emittedOne = yield* Deferred.make<void>();
            const fiber = yield* Viewport.gestures(node, {
                wheel: 0.02,
                onPreview: (action) => Ref.update(previews, Chunk.append(action)),
            }).pipe(
                Stream.runForEach((action) => Ref.update(emitted, Chunk.append(action)).pipe(Effect.andThen(Deferred.succeed(emittedOne, undefined)))),
                Effect.forkScoped,
            );
            yield* Deferred.await(wheelReady);
            const wheelEvent = Object.assign(new Event('wheel', { cancelable: true }), { ctrlKey: true, deltaY: -20, deltaMode: 0, clientX: 60, clientY: 50 });
            target.dispatchEvent(wheelEvent);
            yield* Effect.sync(frameHost.flush);
            yield* Effect.sleep('170 millis');
            yield* Effect.sync(frameHost.flush);
            yield* Deferred.await(emittedOne);
            yield* Fiber.interrupt(fiber);
            const actions = Chunk.toReadonlyArray(yield* Ref.get(emitted));
            const previewActions = Chunk.toReadonlyArray(yield* Ref.get(previews));
            assert.isTrue(wheelEvent.defaultPrevented);
            assert.lengthOf(previewActions, 1);
            assert.isTrue(Option.isSome(previewActions[0] ?? Option.none()));
            assert.lengthOf(actions, 1);
            const [first] = actions;
            assert.strictEqual(first?._tag, 'Scale');
            if (first?._tag === 'Scale') {
                assert.approximately(first.factor, Math.exp(0.4), 1e-6);
                assert.deepStrictEqual(first.origin, { x: 50, y: 30 });
            }
        }, Effect.scoped),
    );

    it.effect(
        'resets preview transform when a pinch gesture ends at unit scale without emitting an action',
        Effect.fnUntraced(function* () {
            const gestureReady = yield* Deferred.make<void>();
            const previewReset = yield* Deferred.make<void>();
            const rawTarget = new EventTarget();
            const target = Object.assign(rawTarget, {
                addEventListener: (type: string, listener: EventListenerOrEventListenerObject | null, options?: boolean | AddEventListenerOptions) => {
                    EventTarget.prototype.addEventListener.call(rawTarget, type, listener, options);
                    if (type === 'gestureend') {
                        Deferred.doneUnsafe(gestureReady, Exit.void);
                    }
                },
                getBoundingClientRect: () => ({ left: 10, top: 20, right: 210, bottom: 180, width: 200, height: 160, x: 10, y: 20, toJSON: () => ({}) }),
                offsetWidth: 200,
                offsetHeight: 160,
                ownerDocument: { defaultView: null },
            });
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    vi.stubGlobal('document', { createElement: () => target });
                }),
                () =>
                    Effect.sync(() => {
                        vi.unstubAllGlobals();
                    }),
            );
            const node = document.createElement('div');
            const previews = yield* Ref.make(Chunk.empty<Option.Option<typeof Viewport.Action.Type>>());
            const emitted = yield* Ref.make(Chunk.empty<typeof Viewport.Action.Type>());
            const fiber = yield* Viewport.gestures(node, {
                wheel: 0.02,
                onPreview: (action) => Ref.update(previews, Chunk.append(action)).pipe(Effect.andThen(Option.isNone(action) ? Deferred.succeed(previewReset, undefined) : Effect.void)),
            }).pipe(
                Stream.runForEach((action) => Ref.update(emitted, Chunk.append(action))),
                Effect.forkScoped,
            );
            yield* Deferred.await(gestureReady);
            target.dispatchEvent(Object.assign(new Event('gesturestart', { cancelable: true }), { scale: 1, rotation: 0, clientX: 60, clientY: 50 }));
            target.dispatchEvent(Object.assign(new Event('gesturechange', { cancelable: true }), { scale: 1.5, rotation: 0, clientX: 60, clientY: 50 }));
            yield* Effect.sync(frameHost.flush);
            target.dispatchEvent(Object.assign(new Event('gestureend', { cancelable: true }), { scale: 1, rotation: 0, clientX: 60, clientY: 50 }));
            yield* Deferred.await(previewReset);
            yield* Fiber.interrupt(fiber);
            const previewActions = Chunk.toReadonlyArray(yield* Ref.get(previews));
            assert.isAbove(previewActions.length, 1);
            assert.isTrue(Option.isSome(previewActions[0] ?? Option.none()));
            assert.isTrue(Option.isNone(previewActions.at(-1) ?? Option.some(Viewport.Action.Reset())));
            assert.deepStrictEqual(Chunk.toReadonlyArray(yield* Ref.get(emitted)), []);
        }, Effect.scoped),
    );

    it.effect(
        'tells its parent about requested or newly rested slides without duplicate movement',
        Effect.fnUntraced(function* () {
            const story = yield* Story.make(Carousel, { count: 3, selected: 1 });
            story.send({ _tag: 'Rested', index: 1 });
            assert.deepStrictEqual(story.current.emitted, []);
            story.send({ _tag: 'Requested', index: 2 }).emitted({ _tag: 'Moved', index: 2 });
            assert.deepStrictEqual(story.current.model, { current: 1 });
            story.send({ _tag: 'Rested', index: 2 }).emitted({ _tag: 'Moved', index: 2 });
            assert.deepStrictEqual(story.current.model, { current: 2 });
        }),
    );

    it('makes only the rested slide available to accessibility in an RTL locale', () => {
        const scene = HtmlScene.start(
            Carousel,
            { count: 3, selected: 1 },
            {
                elements: Html.vocabulary,
                view: (p, h) => p.root(h.div).children(p.viewport(h.div).children([0, 1, 2].map((index) => p.slide(h.div.key(`${index}`), index).children(h.button(`Item ${index}`)))), p.status(h.output), p.previous(h.button), p.next(h.button)),
            },
        ).shared(Messages.Locale, new Intl.Locale('fa'));
        scene.expect(HtmlLocator.role('button', { name: 'Item 1' })).toExist();
        scene.expect(HtmlLocator.role('button', { name: 'Item 0' })).toBeAbsent();
        scene.expect(HtmlLocator.role('button', { name: 'Item 2' })).toBeAbsent();
        scene.expect(HtmlLocator.role('status')).toHaveText('۲ از ۳');
        scene.expect(HtmlLocator.role('button', { name: 'اسلاید قبلی' })).toExist();
        assert.lengthOf(scene.current.all(HtmlLocator.role('button', { name: 'اسلاید بعدی' })), 1);
    });

    it.effect(
        'tracks rested section changes, encodes fragments and maintains exactly one current location',
        Effect.fnUntraced(function* () {
            const play = yield* HtmlPlay.make(SectionNav, {
                sections: [
                    { id: 'start', label: 'Overview' },
                    { id: 'floor A#2', label: 'Plan' },
                ],
            });
            const plan = HtmlLocator.role('link', { name: 'Plan' });
            yield* play.expect(plan).toHaveAttribute('href', '#floor%20A%232');
            play.root.send({ _tag: 'Placed', id: Option.some('start') });
            yield* play.expect(HtmlLocator.role('link', { name: 'Overview' })).toHaveAttribute('aria-current', 'location');
            assert.deepStrictEqual(play.root.emitted, []);
            yield* play.click(plan);
            play.root.send({ _tag: 'Rested', id: Option.some('floor A#2') });
            yield* play.expect(plan).toHaveAttribute('aria-current', 'location');
            yield* play.expect(Locator.attr('aria-current', 'location')).toHaveCount(1);
            play.root.send({ _tag: 'Rested', id: Option.some('floor A#2') });
            yield* TestHost.settle;
            assert.deepStrictEqual(play.root.emitted, [{ _tag: 'Navigated', id: Option.some('floor A#2') }]);
        }, Effect.provide(TestHost.layer())),
    );
});
