import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Hover } from '@rasm/web-interaction/pointer/hover';
import { Array, Effect, MutableRef, Number, Option, Queue, Schema, Stream } from 'effect';
import { TestClock } from 'effect/testing';
import { page, userEvent } from 'vitest/browser';
import { HoverCases } from '#/pointer/hover.cases';

// --- [TYPES] ---------------------------------------------------------------------------

const Part = Schema.Finite.check(Schema.isBetween({ minimum: 0.05, maximum: 0.95 }));
const Point = Schema.Struct({ x: Part, y: Part });

const Journey = Schema.Struct({
    side: Schema.Literals(['left', 'right', 'top', 'bottom']),
    align: Schema.Literals([0, 0.5, 1]),
    row: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4 })),
    from: Point,
    to: Point,
    stride: Schema.Finite.check(Schema.isBetween({ minimum: 1.5, maximum: 40 })),
    pace: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 39 })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const inside = (box: DOMRect, { x, y }: typeof Point.Type) => ({ x: box.left + box.width * x, y: box.top + box.height * y });
const center = (box: DOMRect) => inside(box, { x: 0.5, y: 0.5 });

const pathOf = (from: typeof Point.Type, to: typeof Point.Type, stride: number) => {
    const moves = Number.max(1, Math.floor(Math.hypot(to.x - from.x, to.y - from.y) / stride));
    return Array.makeBy(moves + 1, (at) => ({ x: Math.floor(from.x + ((to.x - from.x) * at) / moves), y: Math.floor(from.y + ((to.y - from.y) * at) / moves) }));
};

// --- [FIXTURES] ------------------------------------------------------------------------

const list = page.getByRole('list', { name: 'Layers' });

const press = (name: string) =>
    Effect.promise(() => {
        page.getByRole('button', { name }).element().focus();
        return userEvent.keyboard('{Enter}');
    });

const marks = (row: number) => Effect.promise(() => expect.element(list.getByRole('listitem').nth(row - 1)).toHaveAttribute('aria-current', 'true'));

const openPopup = Effect.fnUntraced(function* ({ side, align, row }: Pick<typeof Journey.Type, 'side' | 'align' | 'row'>) {
    yield* Effect.promise(() => page.viewport(900, 700));
    const signal = yield* Effect.abortSignal;
    const scripted = (event: Event) => (event.isTrusted ? event : undefined)?.stopImmediatePropagation();
    ['pointermove', 'pointerover', 'pointerleave'].forEach((type) => globalThis.addEventListener(type, scripted, { capture: true, signal }));
    const stacked = side === 'left' || side === 'right';
    const cell = (at: number) => new DOMRect(stacked ? 200 : 200 + 80 * at, stacked ? 200 + 32 * at : 200, 80, 32);
    const rows = yield* attachElement('ul');
    rows.style.cssText = `position:fixed;left:200px;top:200px;margin:0;padding:0;display:flex;flex-direction:${stacked ? 'column' : 'row'}`;
    rows.innerHTML = Array.makeBy(5, (at) => `<li data-row="${at}" style="flex:none;list-style:none;width:80px;height:32px"></li>`).join('');
    const { left, top, right, bottom, width, height } = cell(row);
    const { strip, x, y } = {
        left: { strip: new DOMRect(left - 8, top, 8, height), x: left - 148, y: top + (height - 140) * align },
        right: { strip: new DOMRect(right, top, 8, height), x: right + 8, y: top + (height - 140) * align },
        top: { strip: new DOMRect(left, top - 8, width, 8), x: left + (width - 140) * align, y: top - 148 },
        bottom: { strip: new DOMRect(left, bottom, width, 8), x: left + (width - 140) * align, y: bottom + 8 },
    }[side];
    const popup = yield* attachElement('aside', { id: 'popup' });
    popup.style.cssText = `position:fixed;left:${x}px;top:${y}px;width:140px;height:140px`;
    const reports = MutableRef.make<readonly string[]>([]);
    const answers = yield* Queue.unbounded<string>();
    const args = { item: 'data-row', popup: '#popup' };
    yield* Hover.stream(
        rows,
        args,
        Stream.map(Stream.fromQueue(answers), (current) => ({ ...args, current })),
    ).pipe(
        Stream.runForEach((over) => Effect.sync(() => MutableRef.update(reports, Array.append(Option.getOrElse(over, () => 'none'))))),
        Effect.forkScoped({ startImmediately: true }),
    );
    const under = (point: typeof Point.Type) => [document.elementFromPoint(point.x, point.y)].find((element) => element instanceof HTMLElement) ?? document.body;
    const leave = (element: Element, point: typeof Point.Type, pointerType = 'mouse') =>
        Effect.andThen(
            Effect.sync(() => element.dispatchEvent(new PointerEvent('pointerleave', { composed: true, pointerType, clientX: point.x, clientY: point.y }))),
            TestClock.adjust('0 millis'),
        );
    const move = Effect.fnUntraced(function* (point: typeof Point.Type, before: typeof Point.Type = point) {
        yield* rows.contains(under(before)) && !rows.contains(under(point)) ? leave(rows, point) : Effect.void;
        under(point).dispatchEvent(new PointerEvent('pointermove', { bubbles: true, composed: true, pointerType: 'mouse', clientX: point.x, clientY: point.y }));
        yield* TestClock.adjust('0 millis');
    });
    return { cell, home: cell(row), box: popup.getBoundingClientRect(), strip, rows, popup, stacked, under, move, leave, answer: (current: string) => Effect.andThen(Queue.offer(answers, current), TestClock.adjust('0 millis')), reports: () => MutableRef.get(reports) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop(
    'keeps the popup of a row on every straight way to it, and gives the row up where the pointer stops short',
    { journey: Journey, stop: Part },
    Effect.fnUntraced(function* ({ journey, stop }) {
        const { home, box, strip, popup, under, move, reports } = yield* openPopup(journey);
        const path = pathOf(inside(home, journey.from), inside(box, journey.to), journey.stride);
        const [from] = path;
        const travel = Effect.fnUntraced(function* (points: readonly (typeof Point.Type)[]) {
            yield* Effect.forEach(Array.zip(points, Array.prepend(points, from)), ([point, before]) => Effect.andThen(TestClock.adjust(journey.pace), move(point, before)), { discard: true });
            yield* TestClock.adjust('1 minute');
        });
        yield* move({ x: from.x - 1, y: from.y });
        yield* travel(path);
        assert.deepStrictEqual(reports(), [`${journey.row}`]);
        const [short] = Array.splitAtNonEmpty(path, Math.ceil(path.length * stop));
        const rest = Array.lastNonEmpty(short);
        yield* move(from, inside(box, journey.to));
        yield* travel(short);
        const joins = Number.between(rest.x, { minimum: strip.left - 1, maximum: strip.right }) && Number.between(rest.y, { minimum: strip.top - 1, maximum: strip.bottom });
        assert.strictEqual(reports().at(-1), joins || popup.contains(under(rest)) ? `${journey.row}` : (under(rest).dataset['row'] ?? 'none'));
    }),
);

it.effect.prop(
    'turns to each row before its middle as the pointer sweeps along the list beside an open popup, drifting toward it as a hand does',
    { journey: Journey, goal: Journey.fields.row, depth: Schema.Finite.check(Schema.isBetween({ minimum: 0.05, maximum: 0.5 })), drift: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 0.45 })) },
    Effect.fnUntraced(function* ({ journey, goal, depth, drift }) {
        const { home, stacked, move, reports } = yield* openPopup(journey);
        const ahead = journey.side === 'right' || journey.side === 'bottom' ? 1 : -1;
        const across = ahead > 0 ? depth : 1 - depth;
        const from = inside(home, stacked ? { x: across, y: 0.5 } : { x: 0.5, y: across });
        const step = Math.sign(goal - journey.row);
        const middles = Array.makeBy(Math.abs(goal - journey.row) + 1, (count) => {
            const along = count * step * (stacked ? home.height : home.width);
            const aside = (drift * ahead * (stacked ? home.width : home.height) * count) / 4;
            return { row: journey.row + step * count, x: from.x + (stacked ? aside : along), y: from.y + (stacked ? along : aside) };
        });
        yield* move({ x: from.x - 1, y: from.y });
        yield* move(from);
        const seen = yield* Effect.forEach(Array.zip(middles, middles.slice(1)), ([start, end]) => Effect.forEach(pathOf(start, end, journey.stride).slice(1), (point) => Effect.andThen(TestClock.adjust(journey.pace), move(point)), { discard: true }).pipe(Effect.map(() => reports().at(-1))));
        assert.deepStrictEqual(
            seen,
            middles.slice(1).map(({ row }) => `${row}`),
        );
    }),
);

it.effect(
    'keeps a row for a finger that lifts off the list, and gives it up when the mouse leaves the page from its popup',
    Effect.fnUntraced(function* () {
        const { home, box, rows, move, leave, reports } = yield* openPopup({ side: 'right', align: 0, row: 2 });
        yield* move({ x: home.x, y: home.y });
        yield* move(center(home));
        yield* leave(rows, center(home), 'touch');
        yield* TestClock.adjust('1 minute');
        yield* move(center(box), center(home));
        assert.deepStrictEqual(reports(), ['2']);
        yield* leave(document.documentElement, { x: box.x, y: -1 });
        assert.deepStrictEqual(reports(), ['2', 'none']);
    }),
);

it.effect(
    'tells the answer to an earlier row from a key, however late a busy page gives it',
    Effect.fnUntraced(function* () {
        const { cell, rows, move, leave, answer, reports } = yield* openPopup({ side: 'right', align: 0, row: 1 });
        const over = Array.map([1, 2, 3], (at) => center(cell(at)));
        yield* move(center(cell(0)));
        yield* Effect.forEach(over, (point) => move(point), { discard: true });
        yield* Effect.forEach(['1', '2', '3'], answer, { discard: true });
        assert.deepStrictEqual(reports(), ['1', '2', '3']);
        yield* leave(rows, { x: 0, y: 0 });
        assert.deepStrictEqual(reports(), ['1', '2', '3', 'none']);
    }),
);

it.live(
    'lets a mouse reach the popup its row opened and press a button there, then turns to another row, and ends in a frame beside its popup',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoverCases.previews);
        const at = coordsIn(page.getByRole('list', { name: 'Sheets' }));
        yield* pointer(at(20, 50), at(22, 50));
        yield* expectStatus('Previews', 'S2');
        yield* pointer(at(150, 60), at(180, 85), at(210, 90), at(260, 100));
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Open S2' })));
        yield* expectStatus('Previews', 'S2');
        yield* pointer(at(100, 140));
        yield* expectStatus('Previews', 'S2 S4');
        yield* pointer(at(180, 145), at(260, 150));
        yield* expectStatus('Previews', 'S2 S4');
        yield* pointer(at(640, 150));
        yield* expectStatus('Previews', 'S2 S4 none');
    }),
);

it.live(
    'follows the pointer from row to row, never a list that scrolls under it',
    Effect.fnUntraced(function* () {
        const { recordEvents, pointer, expectStatus, coordsIn } = yield* openCase(HoverCases.rows);
        const at = coordsIn(list);
        yield* pointer(at(20, 10), at(22, 10), at(22, 50));
        yield* expectStatus('Reports', 'L1 L2');
        const entered = yield* recordEvents('pointerover');
        list.element().scrollBy({ top: 80, behavior: 'instant' });
        yield* Effect.promise(() => expect.poll(() => entered().length).toBeGreaterThan(0));
        yield* pointer(at(22, 90));
        yield* expectStatus('Reports', 'L1 L2 L5');
        yield* pointer(at(23, 300));
        yield* expectStatus('Reports', 'L1 L2 L5 none');
    }),
);

it.live(
    'gives way to a key until the pointer travels',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoverCases.rows);
        const at = coordsIn(list);
        yield* pointer(at(20, 10), at(22, 38));
        yield* expectStatus('Reports', 'L1');
        yield* press('Next layer');
        yield* press('Next layer');
        yield* marks(3);
        yield* pointer(at(22, 40), at(22, 39));
        yield* marks(3);
        yield* pointer(at(30, 39));
        yield* expectStatus('Reports', 'L1 L1');
        yield* marks(1);
    }),
);

it.live(
    'reports nothing while suppressed, then waits for the pointer to travel',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoverCases.rows);
        const at = coordsIn(list);
        yield* pointer(at(20, 10), at(22, 10));
        yield* expectStatus('Reports', 'L1');
        yield* press('Hold still');
        yield* expectStatus('Reports', 'L1 none');
        yield* pointer(at(22, 50));
        yield* press('Hold still');
        yield* pointer(at(23, 50));
        yield* expectStatus('Reports', 'L1 none');
        yield* pointer(at(30, 50));
        yield* expectStatus('Reports', 'L1 none L2');
    }),
);
