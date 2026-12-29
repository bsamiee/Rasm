import { assert, expect } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { Effect } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const openControl = (selector: string) =>
    Effect.fnUntraced(function* (state: Parameters<typeof openCase>[0]) {
        const opened = yield* openCase(state, { style: 'inline-size: 320px; margin: 40px' });
        const find = () => opened.container.querySelector<HTMLElement>(selector);
        yield* Effect.promise(() =>
            expect
                .poll(() => {
                    const control = find();
                    return control !== null && (Object.hasOwn(control.dataset, 'disabled') || control.style.touchAction !== '');
                })
                .toBe(true),
        );
        const at = (x: number, y = 0.5, offsetX = 0) => {
            const { left, top, width, height } = (find() ?? assert.fail(`Missing ${selector}`)).getBoundingClientRect();
            return { coords: { x: left + width * x + offsetX, y: top + height * y } };
        };
        return { ...opened, at };
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { openControl };
