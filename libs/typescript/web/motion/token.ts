import { Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const scale = { 'spatial-fast': { travels: true, step: -1 }, spatial: { travels: true, step: 0 }, 'spatial-slow': { travels: true, step: 1 }, 'effects-fast': { travels: false, step: -1 }, effects: { travels: false, step: 0 }, 'effects-slow': { travels: false, step: 1 } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Token = Schema.Literals(Struct.keys(scale));

// --- [OPERATIONS] ----------------------------------------------------------------------

const MotionToken = Object.assign(Token, {
    scale,
    timing: (node: Element, token: typeof Token.Type): { readonly duration: number; readonly easing: string } => {
        const style = getComputedStyle(node);
        const duration = style.getPropertyValue(`--motion-${token}-duration`);
        return { duration: Number.parseFloat(duration || '0') * (duration.endsWith('ms') ? 1 : 1000), easing: style.getPropertyValue(`--motion-${token}-easing`) || 'linear' };
    },
    hasTravel: (node: Element): boolean => Number.parseFloat(getComputedStyle(node).getPropertyValue('--motion-travel')) > 0,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MotionToken };
