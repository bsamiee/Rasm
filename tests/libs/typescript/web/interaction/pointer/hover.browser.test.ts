import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Hover } from '@rasm/web-interaction/pointer/hover';
import { Array, Effect, MutableRef, Number, Option, Schema, Stream } from 'effect';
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
    steps: Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 14 })),
    pace: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 39 })),
});

// --- [FIXTURES] ------------------------------------------------------------------------

const list = page.getByRole('list', { name: 'Layers' });

const press = (name: string) =>
    Effect.promise(() => {
        page.getByRole('button', { name }).element().focus();
        return userEvent.keyboard('{Enter}');
    });

const marks = (row: number) => Effect.promise(() => expect.element(list.getByRole('listitem').nth(row - 1)).toHaveAttribute('aria-current', 'true'));

const inside = (box: DOMRect, { x, y }: typeof Point.Type) => ({ x: box.left + box.width * x, y: box.top + box.height * y });

const openPopup = Effect.fnUntraced(function* ({ side, align, row }: Pick<typeof Journey.Type, 'side' | 'align' | 'row'>) {
    yield* Effect.promise(() => page.viewport(900, 700));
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
    yield* Hover.stream(rows, { item: 'data-row', popup: '#popup' }).pipe(
        Stream.runForEach((over) => Effect.sync(() => MutableRef.update(reports, Array.append(Option.getOrElse(over, () => 'none'))))),
        Effect.forkScoped({ startImmediately: true }),
    );
    const under = (point: typeof Point.Type) => [document.elementFromPoint(point.x, point.y)].find((element) => element instanceof HTMLElement) ?? document.body;
    const move = Effect.fnUntraced(function* (point: typeof Point.Type, before: typeof Point.Type = point) {
        const init = { bubbles: true, composed: true, pointerType: 'mouse', clientX: point.x, clientY: point.y };
        (rows.contains(under(before)) && !rows.contains(under(point)) ? rows : undefined)?.dispatchEvent(new PointerEvent('pointerleave', { ...init, bubbles: false }));
        under(point).dispatchEvent(new PointerEvent('pointermove', init));
        yield* TestClock.adjust('0 millis');
    });
    return { home: cell(row), box: popup.getBoundingClientRect(), strip, popup, stacked, under, move, reports: () => MutableRef.get(reports) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop(
    'keeps the popup of a row on every straight way to it, and gives the row up where the pointer stops short',
    { journey: Journey, stop: Part },
    Effect.fnUntraced(function* ({ journey, stop }) {
        const { home, box, strip, popup, under, move, reports } = yield* openPopup(journey);
        const from = inside(home, journey.from);
        const to = inside(box, journey.to);
        const way = (part: number) => ({ x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part });
        const travel = Effect.fnUntraced(function* (moves: number) {
            const points = Array.makeBy(moves + 1, (at) => way(at / journey.steps));
            yield* Effect.forEach(Array.zip(points, Array.prepend(points, from)), ([point, before]) => Effect.andThen(TestClock.adjust(journey.pace), move(point, before)), { discard: true });
            yield* TestClock.adjust('1 minute');
        });
        yield* move({ x: from.x - 1, y: from.y });
        yield* travel(journey.steps);
        assert.deepStrictEqual(reports(), [`${journey.row}`]);
        const moves = Math.ceil(journey.steps * stop);
        const rest = way(moves / journey.steps);
        yield* move(from, to);
        yield* travel(moves);
        const joins = Number.between(rest.x, { minimum: strip.left - 1, maximum: strip.right }) && Number.between(rest.y, { minimum: strip.top - 1, maximum: strip.bottom });
        assert.strictEqual(reports().at(-1), joins || popup.contains(under(rest)) ? `${journey.row}` : (under(rest).dataset['row'] ?? 'none'));
    }),
);

it.effect.prop(
    'turns to each row at once as the pointer sweeps along the list beside an open popup, drifting toward it as a hand does',
    { journey: Journey, goal: Journey.fields.row, depth: Schema.Finite.check(Schema.isBetween({ minimum: 0.05, maximum: 0.5 })), drift: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 0.45 })) },
    Effect.fnUntraced(function* ({ journey, goal, depth, drift }) {
        const { home, stacked, move, reports } = yield* openPopup(journey);
        const ahead = journey.side === 'right' || journey.side === 'bottom' ? 1 : -1;
        const across = ahead > 0 ? depth : 1 - depth;
        const from = inside(home, stacked ? { x: across, y: 0.5 } : { x: 0.5, y: across });
        const step = Math.sign(goal - journey.row);
        const counts = Array.makeBy(Math.abs(goal - journey.row), Number.increment);
        yield* move({ x: from.x - 1, y: from.y });
        yield* move(from);
        const seen = yield* Effect.forEach(
            counts,
            Effect.fnUntraced(function* (count) {
                const along = count * (stacked ? home.height : home.width);
                const aside = (drift * ahead * (stacked ? home.width : home.height) * count) / 4;
                yield* TestClock.adjust(journey.pace);
                yield* move(stacked ? { x: from.x + aside, y: from.y + along * step } : { x: from.x + along * step, y: from.y + aside }, from);
                return reports().at(-1);
            }),
        );
        assert.deepStrictEqual(
            seen,
            Array.map(counts, (count) => `${journey.row + step * count}`),
        );
    }),
);

it.live(
    'lets a mouse reach the popup its row opened and press a button there, then turns to another row',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoverCases.previews);
        const at = within(page.getByRole('list', { name: 'Sheets' }));
        yield* point(at(20, 50), at(22, 50));
        yield* reads('Previews', 'S2');
        yield* point(at(150, 60), at(180, 85), at(210, 90), at(260, 100));
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Open S2' })));
        yield* reads('Previews', 'S2');
        yield* point(at(100, 140));
        yield* reads('Previews', 'S2 S4');
        yield* point(at(100, 300));
        yield* reads('Previews', 'S2 S4 none');
    }),
);

it.live(
    'follows the pointer from row to row, never a list that scrolls under it',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoverCases.rows);
        const at = within(list);
        yield* point(at(20, 10), at(22, 10), at(22, 50));
        yield* reads('Reports', 'L1 L2');
        list.element().scrollBy({ top: 80, behavior: 'instant' });
        yield* Effect.sleep('150 millis');
        yield* reads('Reports', 'L1 L2');
        yield* point(at(23, 50));
        yield* reads('Reports', 'L1 L2 L4');
        yield* point(at(23, 300));
        yield* reads('Reports', 'L1 L2 L4 none');
    }),
);

it.live(
    'gives way to a key until the pointer travels',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoverCases.rows);
        const at = within(list);
        yield* point(at(20, 10), at(22, 38));
        yield* reads('Reports', 'L1');
        yield* press('Next layer');
        yield* press('Next layer');
        yield* marks(3);
        yield* point(at(22, 40), at(22, 39));
        yield* marks(3);
        yield* point(at(30, 39));
        yield* reads('Reports', 'L1 L1');
        yield* marks(1);
    }),
);

it.live(
    'reports nothing while suppressed, then waits for the pointer to travel',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(HoverCases.rows);
        const at = within(list);
        yield* point(at(20, 10), at(22, 10));
        yield* reads('Reports', 'L1');
        yield* press('Hold still');
        yield* reads('Reports', 'L1 none');
        yield* point(at(22, 50));
        yield* press('Hold still');
        yield* point(at(23, 50));
        yield* reads('Reports', 'L1 none');
        yield* point(at(30, 50));
        yield* reads('Reports', 'L1 none L2');
    }),
);
