import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect, MutableRef } from 'effect';
import { page } from 'vitest/browser';
import { FloatingPanelCases } from '#/overlays/floating-panel.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = (name: string) => page.getByRole('button', { name, exact: true });

const press = (name: string) => Effect.promise(() => button(name).click());

const panel = page.getByRole('dialog', { name: 'Layers' });

const expectOpen = () => Effect.promise(() => expect.element(panel).toBeVisible());

const expectPosition = (x: number, y: number) =>
    Effect.promise(() =>
        expect
            .poll(() => {
                const frame = document.querySelector("[part~='Panel-frame']")?.getBoundingClientRect();
                const viewport = document.querySelector("[part~='Panel-viewport']")?.getBoundingClientRect();
                return frame === undefined || viewport === undefined ? undefined : [Math.round(frame.left - viewport.left), Math.round(frame.top - viewport.top)].map((distance) => distance + 0);
            })
            .toStrictEqual([x, y]),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'stays open beside a page in use, folds to its summary, and gives the focus back to its button',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus } = yield* openCase(FloatingPanelCases.page);
        yield* press('Open layers');
        yield* expectOpen();
        yield* Effect.promise(() => page.getByRole('status', { name: 'Count' }).click());
        yield* expectOpen();
        yield* press('Collapse');
        yield* Effect.promise(() => expect.element(page.getByText('Four layers')).toBeVisible());
        yield* press('Collapse');
        yield* press('Pressed 0');
        yield* Effect.promise(() => expect.element(button('Pressed 1')).toBeVisible());
        yield* keyboard('{Escape}');
        yield* Effect.promise(() => expect.element(panel).not.toBeInTheDocument());
        yield* expectFocus(button('Open layers'));
    }),
);

it.live(
    'moves by its header and by keys as far as the window goes, and keeps its place when it opens again',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, coordsIn } = yield* openCase(FloatingPanelCases.page);
        yield* press('Open layers');
        yield* expectOpen();
        yield* expectPosition(0, 0);
        const locate = coordsIn(page.getByRole('heading', { name: 'Layers' }));
        yield* pointer({ keys: '[MouseLeft>]', ...locate(4, 4) }, locate(8, 4));
        yield* Effect.promise(() => expect.poll(() => document.querySelector("[part~='Panel-frame'][data-dragging]")).not.toBeNull());
        yield* pointer(locate(127, 84));
        yield* Effect.sleep('120 millis');
        yield* pointer({ keys: '[/MouseLeft]', ...locate(127, 84) });
        yield* expectPosition(120, 80);
        yield* Effect.sync(() => button('Move with the arrow keys').element().focus());
        yield* keyboard('{Shift>}{ArrowLeft}{ArrowUp}{/Shift}');
        yield* expectPosition(0, 0);
        const line = document.querySelector("[part~='Panel-header']")?.getBoundingClientRect().height ?? 0;
        yield* keyboard('{ArrowDown}');
        yield* expectPosition(0, Math.round(line));
        yield* press('Close');
        yield* press('Open layers');
        yield* expectPosition(0, Math.round(line));
    }),
);

it.live(
    'goes on in a window of its own with its language and its looks, and comes back when that window closes',
    Effect.fnUntraced(function* () {
        const { expectStatus } = yield* openCase(FloatingPanelCases.persian);
        const panelWindow = MutableRef.make<Window | null>(null);
        const iframe = document.createElement('iframe');
        yield* Effect.acquireRelease(
            Effect.sync(() => document.body.append(iframe)),
            () => Effect.sync(() => iframe.remove()),
        );
        const { open } = globalThis;
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                Object.defineProperty(globalThis, 'documentPictureInPicture', { configurable: true, value: { requestWindow: () => Promise.reject(new Error('no window')) } });
                Object.assign(globalThis, { open: () => MutableRef.setAndGet(panelWindow, iframe.contentWindow) });
            }),
            () =>
                Effect.sync(() => {
                    Object.assign(globalThis, { open });
                    Reflect.deleteProperty(globalThis, 'documentPictureInPicture');
                }),
        );
        yield* press('Open layers');
        yield* press('باز کردن در پنجرهٔ جدا');
        const findButton = () => MutableRef.get(panelWindow)?.document.querySelector<HTMLElement>('main button');
        yield* Effect.promise(() => expect.poll(() => findButton()?.textContent).toBe('Pressed 0'));
        findButton()?.click();
        yield* expectStatus('Count', '1');
        yield* Effect.promise(() => expect.poll(() => findButton()?.textContent).toBe('Pressed 1'));

        const inner = MutableRef.get(panelWindow)?.document;
        const pressShortcut = () =>
            ['keydown', 'keyup'].map((type) => {
                const event = new KeyboardEvent(type, { key: 'k', code: 'KeyK', altKey: true, bubbles: true, cancelable: true, composed: true });
                inner?.body.dispatchEvent(event);
                return event.defaultPrevented;
            })[0];
        yield* Effect.promise(() => expect.poll(pressShortcut).toBe(true));
        yield* expectStatus('Count', '2');
        const findInner = (text: string) => [...(inner?.querySelectorAll('button') ?? [])].find(({ textContent }) => textContent === text);
        findInner('Clear layers')?.dispatchEvent(new PointerEvent('pointerover', { pointerType: 'mouse', bubbles: true, composed: true }));
        yield* Effect.promise(() => expect.poll(() => [...(inner?.querySelectorAll('[part~="Tooltip-popup"]') ?? [])].some((tooltip) => tooltip.checkVisibility() && tooltip.textContent === 'Asks before it clears')).toBe(true));
        findInner('Clear layers')?.click();
        yield* Effect.promise(() => expect.poll(() => findInner('Clear')).toBeDefined());
        findInner('Clear')?.click();
        yield* Effect.promise(() => expect.poll(() => findInner('cleared')).toBeDefined());

        expect(findButton()?.closest('main')?.lang).toBe('fa');
        expect(getComputedStyle(findButton()?.ownerDocument.documentElement ?? document.body).getPropertyValue('--radius-popup')).toBe(getComputedStyle(document.documentElement).getPropertyValue('--radius-popup'));

        yield* press('باز کردن در پنجرهٔ جدا');
        yield* Effect.promise(() => expect.element(button('Pressed 2')).toBeVisible());
    }),
);
