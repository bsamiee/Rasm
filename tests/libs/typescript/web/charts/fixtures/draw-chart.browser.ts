import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import type { ChartValue } from '@tanstack/charts/types';
import { Array, Effect, Number, Order, Scheduler } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import type { Case } from 'effect/ui/testing';
import { expect } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import type { examplePage } from '#/fixtures/example-page.browser';

// --- [VALUES] --------------------------------------------------------------------------

const frame = Effect.callback<void>((resume) => {
    requestAnimationFrame(() => {
        resume(Effect.void);
    });
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const drawChart = Effect.fnUntraced(function* <Data extends object>(state: Case.Case<ReturnType<typeof examplePage<Data, unknown, ChartValue, ChartValue>>>, properties: Partial<HTMLElement> = {}, inlineSize?: number) {
    yield* Effect.promise(() => page.viewport(800, 720));
    yield* Effect.promise(() => userEvent.unhover(document.body));
    const container = yield* attachElement('div', properties);
    container.style.inlineSize = inlineSize === undefined ? '' : `${inlineSize}px`;
    const root = yield* Effect.provideService(BrowserCase.mount(state, container), Scheduler.Scheduler, new Scheduler.MixedScheduler('sync'));
    const surface = yield* Effect.fromNullishOr(container.querySelector<HTMLElement>('[role=slider]'));
    const picture = yield* Effect.fromNullishOr(container.querySelector<SVGSVGElement>('.part-Chart-plot > svg'));
    yield* Effect.promise(() => expect.poll(() => Math.abs(picture.viewBox.baseVal.width - surface.getBoundingClientRect().width), { timeout: 20_000 }).toBeLessThan(1));
    yield* animationsOf(container).finish;
    const labels = () => [...container.querySelectorAll('svg text')].map((node) => ({ text: words(node), x: globalThis.Number(node.getAttribute('x')), y: globalThis.Number(node.getAttribute('y')) }));
    const ticks = (along: 'x' | 'y') => {
        const lines = Object.values(Array.groupBy(labels(), (label) => `${Math.round(label[along === 'x' ? 'y' : 'x'])}`));
        const byLength = Order.mapInput(Number.Order, ({ length }: ReturnType<typeof labels>) => length);
        return Array.isReadonlyArrayNonEmpty(lines) ? Array.max(lines, byLength) : [];
    };
    const act = (run: () => Promise<unknown>) => Effect.andThen(Effect.promise(run), settled);
    const at = (x: number, y: number) => ({ position: { x: Math.round(x), y: Math.round(y) } });
    return {
        container,
        root,
        surface,
        ticks,
        middle: (text: string) => labels().find((label) => label.text === text)?.x ?? 0,
        valueAt: (along: 'x' | 'y', position: number) => {
            const read = ticks(along).map((label) => ({ at: label[along], value: digits(label.text) }));
            const first = read[0] ?? { at: 0, value: 0 };
            const last = read.at(-1) ?? first;
            return first.value + ((position - first.at) / (last.at - first.at)) * (last.value - first.value);
        },
        marks: () =>
            [...container.querySelectorAll<SVGGraphicsElement>('[data-series]')].map((node) => {
                const { x, y, width, height } = node.getBBox();
                const { e, f } = node.getCTM() ?? new DOMMatrix();
                return { tag: node.tagName, series: node.dataset['series'], opacity: node.getAttribute('opacity'), x: x + e + width / 2, y: y + f + height / 2, left: x + e, right: x + e + width, width, top: y + f, bottom: y + f + height };
            }),
        hold: (data: Data) =>
            Effect.callback<void>((resume) => {
                const observer = new MutationObserver(() => {
                    container
                        .querySelector('.part-Chart-marks')
                        ?.getAnimations({ subtree: true })
                        .forEach((move) => {
                            move.pause();
                            observer.disconnect();
                            resume(Effect.void);
                        });
                });
                observer.observe(container, { attributes: true, childList: true, subtree: true });
                root.send({ _tag: 'Supplied', data });
            }).pipe(Effect.andThen(settled)),
        reported: () => container.querySelector('output')?.textContent,
        tooltips: () => [...container.querySelectorAll<HTMLElement>('.part-Chart-tooltip')].map((tooltip) => (tooltip.checkVisibility() ? [...tooltip.querySelectorAll('strong, dl > div, p')].map(rowOf).join(' | ') : null)),
        point: (x: number, y: number) =>
            Effect.andThen(
                act(() => userEvent.hover(surface, at(x - 3, y))),
                act(() => userEvent.hover(surface, at(x, y))),
            ),
        press: (x: number, y: number) => act(() => userEvent.click(surface, at(x, y))),
        drag: (from: number, to: number, y: number) => act(() => userEvent.dragAndDrop(surface, surface, { sourcePosition: at(from, y).position, targetPosition: at(to, y).position, steps: 6 })),
        keys: (names: string) => act(() => userEvent.keyboard(names)),
        frame,
        act,
    };
});

const settled = Effect.forEach(['input', 'gesture', 'page'], () => frame, { discard: true });

const digits = (text: string) => globalThis.Number(/\d+(?:\.\d+)?/v.exec(text.replaceAll(/[\u{6F0}-\u{6F9}]/gv, (digit) => `${digit.charCodeAt(0) - 0x06_f0}`))?.[0]);
const words = (element: Element) => element.textContent.replaceAll(/\s+/gv, ' ').trim();
const rowOf = (row: Element) => (row.children.length === 0 ? words(row) : [...row.children].map(words).filter(Boolean).join(' '));

// --- [EXPORTS] -------------------------------------------------------------------------

export { drawChart };
