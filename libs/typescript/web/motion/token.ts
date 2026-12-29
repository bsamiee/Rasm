import { Schema, Struct } from 'effect';
import { memo, secondsToMilliseconds } from 'motion-utils';
import { Transition } from '#/transition';

// --- [VALUES] --------------------------------------------------------------------------

const scale = { 'spatial-fast': { hasTravel: true, step: -1 }, spatial: { hasTravel: true, step: 0 }, 'spatial-slow': { hasTravel: true, step: 1 }, 'effects-fast': { hasTravel: false, step: -1 }, effects: { hasTravel: false, step: 0 }, 'effects-slow': { hasTravel: false, step: 1 } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Token = Schema.Literals(Struct.keys(scale));

// --- [OPERATIONS] ----------------------------------------------------------------------

const referenceDuration = memo(() => Transition.spring('1 second').timing().duration);

const advances = (node: Element) => node.ownerDocument.visibilityState === 'visible';

const MotionToken = Object.assign(Token, {
    scale,
    timing: (node: Element, token: typeof Token.Type): { readonly duration: number; readonly easing: string } => {
        const style = getComputedStyle(node);
        const prefix = `--motion-${token}`;
        const length = style.getPropertyValue(`${prefix}-duration`).trim();
        const value = Number.parseFloat(length || '0');
        const duration = length.endsWith('ms') ? value : secondsToMilliseconds(value);
        return { duration: advances(node) ? duration : 0, easing: style.getPropertyValue(`${prefix}-easing`) || 'linear' };
    },
    transition: (node: Element, token: typeof Token.Type): Transition => {
        const { duration } = MotionToken.timing(node, token);
        return duration > 0 ? Transition.spring(secondsToMilliseconds(duration / referenceDuration())) : Transition.instant;
    },
    hasTravel: (node: Element): boolean => advances(node) && Number.parseFloat(getComputedStyle(node).getPropertyValue('--motion-travel')) > 0,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MotionToken };
