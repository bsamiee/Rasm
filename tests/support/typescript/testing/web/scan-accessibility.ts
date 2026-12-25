import type { Locator } from '@playwright/test';
import axe from 'axe-core';

// --- [VALUES] --------------------------------------------------------------------------

const WCAG = ['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'wcag22aa'];

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface Window {
        readonly axe: typeof axe;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scan = async (element: Element, { exclude, rules, runOnly }: { readonly exclude: string[]; readonly rules: axe.RuleObject; readonly runOnly: string[] }) => {
    const settle = async (): Promise<void> => {
        const { promise, resolve } = Promise.withResolvers<void>();
        requestAnimationFrame(() => {
            requestAnimationFrame(() => resolve());
        });
        await promise;
        const moving = document.getAnimations().filter(({ playState, timeline, effect }) => playState === 'running' && timeline === document.timeline && Number.isFinite(effect?.getComputedTiming().endTime));
        moving.forEach((animation) => {
            animation.finish();
        });
        await Promise.allSettled(moving.map(({ finished }) => finished));
        return moving.length === 0 && document.querySelector('[data-starting-style]') === null ? undefined : settle();
    };
    await settle();
    const { violations } = await globalThis.window.axe.run({ include: element, exclude }, { resultTypes: ['violations'], rules, runOnly });
    return violations.map(({ id, help, nodes }) => ({ id, help, targets: nodes.map(({ target }) => target.join(' ')) }));
};

const scanAccessibility = (target: Element | Locator, { exclude = [], rules = {} }: { readonly exclude?: string[]; readonly rules?: axe.RuleObject } = {}) => {
    const options = { exclude, rules, runOnly: WCAG };
    return 'evaluate' in target ? target.evaluate(axe.source).then(() => target.evaluate(scan, options)) : scan(target, options);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { scanAccessibility };
