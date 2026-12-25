import { Schema, Struct } from 'effect';
import type { Html } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const AXES = ['x', 'y', 'z'] as const;

const TERMS = {
    x: { identity: '0px', limit: 'translateLimit', isMirrored: true, isDirectional: true },
    y: { identity: '0px', limit: 'translateLimit', isMirrored: true, isDirectional: false },
    z: { identity: '0px', limit: 'translateLimit', isMirrored: false, isDirectional: false },
    rotateX: { identity: '0deg', limit: 'rotateLimit', isMirrored: true, isDirectional: false },
    rotateY: { identity: '0deg', limit: 'rotateLimit', isMirrored: true, isDirectional: true },
    rotateZ: { identity: '0deg', limit: 'rotateLimit', isMirrored: true, isDirectional: true },
    scale: { identity: '1', limit: 'falloff', isMirrored: false, isDirectional: false },
    opacity: { identity: '1', limit: 'falloff', isMirrored: false, isDirectional: false },
    brightness: { identity: '1', limit: 'falloff', isMirrored: false, isDirectional: false },
    saturate: { identity: '1', limit: 'falloff', isMirrored: false, isDirectional: false },
    blur: { identity: '0px', limit: 'falloff', isMirrored: false, isDirectional: false },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

const ItemStyle = Schema.Struct({ ...Struct.Record([...AXES, 'rotateX', 'rotateY', 'rotateZ', 'blur'], Schema.optionalKey(Schema.String)), ...Struct.Record(['scale', 'opacity', 'brightness', 'saturate'], Schema.optionalKey(Schema.Finite)) });

const SideStyle = Schema.Struct({ ...ItemStyle.fields, ...Struct.Record(['translateLimit', 'rotateLimit', 'falloff'], Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0)))) });

const Options = Schema.Struct({ front: Schema.optionalKey(ItemStyle), next: Schema.optionalKey(SideStyle), previous: Schema.optionalKey(SideStyle), origin: Schema.optionalKey(Schema.Struct(Struct.pick(ItemStyle.fields, AXES))), upright: Schema.optionalKey(Schema.Boolean) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const offsetExpression =
    (name: keyof typeof TERMS) =>
    ({ front = {}, next = {}, previous = {} }: typeof Options.Type): string => {
        const { identity, limit, isMirrored, isDirectional } = TERMS[name];
        const isSaturating = limit === 'falloff';
        const { [name]: frontValue = identity } = front;
        const { [name]: nextValue = identity, [limit]: nextLimit = isSaturating ? 1 : undefined } = next;
        const { [name]: previousValue, [limit]: previousLimit = nextLimit } = previous;
        const termOf = (value: string | number, distance: string, falloff = Infinity) => {
            const clamped = falloff === Infinity ? distance : `clamp(-${falloff}, ${distance}, ${falloff})`;
            return isSaturating ? `((${value}) - (${frontValue})) * min(1, ${distance} / ${falloff})` : `(${value}) * ${clamped}`;
        };
        const sideTerms =
            previousValue === undefined && previousLimit === nextLimit
                ? [termOf(nextValue, isMirrored ? 'var(--arrangement-offset)' : 'abs(var(--arrangement-offset))', nextLimit)]
                : [termOf(nextValue, 'max(0, var(--arrangement-offset))', nextLimit), termOf(previousValue ?? (isMirrored ? `-1 * (${nextValue})` : nextValue), 'max(0, -1 * var(--arrangement-offset))', previousLimit)];
        const frontTerm = isSaturating ? [`(${frontValue})`] : [`(${frontValue}) * max(0, 1 - abs(var(--arrangement-offset)))`].slice(frontValue === identity ? 1 : 0);
        return `(${[...frontTerm, ...sideTerms].join(' + ')})${isDirectional ? ' * var(--inline-direction, 1)' : ''}`;
    };

const style = (options: typeof Options.Type, { to = options, progress = '--phase' }: { readonly to?: typeof Options.Type; readonly progress?: `--${string}` } = {}): Html.Style => {
    const arrangements = [options, to];
    const blend = (read: (side: typeof Options.Type) => string) => `calc(${to === options ? read(options) : `(${read(options)}) * (1 - var(${progress})) + (${read(to)}) * var(${progress})`})`;
    const definedNames = <Name extends keyof typeof TERMS>(names: readonly Name[]) => names.filter((name) => arrangements.some(({ front, next, previous }) => [front, next, previous].some((place) => place?.[name] !== undefined)));
    const functionsOf = (names: readonly Exclude<keyof typeof TERMS, (typeof AXES)[number] | 'opacity'>[]) => definedNames(names).map((name) => `${name}(${blend(offsetExpression(name))})`);
    const translateOf = (read: (axis: (typeof AXES)[number]) => (side: typeof Options.Type) => string) => `translate3d(${AXES.map((axis) => blend(read(axis))).join(', ')})`;
    const originOffset =
        (sign: 1 | -1) =>
        (axis: (typeof AXES)[number]) =>
        ({ origin = {} }: typeof Options.Type) =>
            origin[axis] === undefined ? '0px' : `${sign} * (${origin[axis]})${TERMS[axis].isDirectional ? ' * var(--inline-direction, 1)' : ''}`;
    const originTranslate = (sign: 1 | -1) => (arrangements.some(({ origin }) => origin !== undefined) ? [translateOf(originOffset(sign))] : []);
    const rotations = definedNames(['rotateX', 'rotateY', 'rotateZ']);
    const counterRotations = arrangements.some(({ upright }) => upright) ? rotations.toReversed().map((name) => `${name}(${blend((side) => `${side.upright === true ? -1 : 0} * ${offsetExpression(name)(side)}`)})`) : [];
    return {
        transform: [...(definedNames(AXES).length > 0 ? [translateOf(offsetExpression)] : []), ...originTranslate(1), ...functionsOf(rotations), ...originTranslate(-1), ...counterRotations, ...functionsOf(['scale'])].join(' '),
        filter: functionsOf(['brightness', 'saturate', 'blur']).join(' '),
        opacity: definedNames(['opacity'])
            .map((name) => blend(offsetExpression(name)))
            .join(''),
    };
};

const Arrangement = Object.assign(Options, { style });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Arrangement };
