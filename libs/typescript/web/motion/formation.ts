import { Schema, Struct } from 'effect';
import type { Html } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const AXES = ['x', 'y', 'z'] as const;

const TERMS = {
    x: { zero: '0px', limit: 'moveLimit', mirrors: true, flips: true },
    y: { zero: '0px', limit: 'moveLimit', mirrors: true, flips: false },
    z: { zero: '0px', limit: 'moveLimit', mirrors: false, flips: false },
    rotateX: { zero: '0deg', limit: 'turnLimit', mirrors: true, flips: false },
    rotateY: { zero: '0deg', limit: 'turnLimit', mirrors: true, flips: true },
    rotateZ: { zero: '0deg', limit: 'turnLimit', mirrors: true, flips: true },
    scale: { zero: '1', limit: 'reach', mirrors: false, flips: false },
    opacity: { zero: '1', limit: 'reach', mirrors: false, flips: false },
    brightness: { zero: '1', limit: 'reach', mirrors: false, flips: false },
    saturate: { zero: '1', limit: 'reach', mirrors: false, flips: false },
    blur: { zero: '0px', limit: 'reach', mirrors: false, flips: false },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Look = Schema.Struct({ ...Struct.Record([...AXES, 'rotateX', 'rotateY', 'rotateZ', 'blur'], Schema.optionalKey(Schema.String)), ...Struct.Record(['scale', 'opacity', 'brightness', 'saturate'], Schema.optionalKey(Schema.Finite)) });

const Place = Schema.Struct({ ...Look.fields, ...Struct.Record(['moveLimit', 'turnLimit', 'reach'], Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0)))) });

const Options = Schema.Struct({ front: Schema.optionalKey(Look), next: Schema.optionalKey(Place), previous: Schema.optionalKey(Place), origin: Schema.optionalKey(Schema.Struct(Struct.pick(Look.fields, AXES))), upright: Schema.optionalKey(Schema.Boolean) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const placed =
    (name: keyof typeof TERMS) =>
    ({ front = {}, next = {}, previous = {} }: typeof Options.Type): string => {
        const { zero, limit, mirrors, flips } = TERMS[name];
        const settles = limit === 'reach';
        const { [name]: start = zero } = front;
        const { [name]: ahead = zero, [limit]: far = settles ? 1 : undefined } = next;
        const { [name]: behind, [limit]: back = far } = previous;
        const toward = (place: string | number, places: string, reach = Infinity) => {
            const limited = reach === Infinity ? places : `clamp(-${reach}, ${places}, ${reach})`;
            return settles ? `((${place}) - (${start})) * min(1, ${places} / ${reach})` : `(${place}) * ${limited}`;
        };
        const sides = behind === undefined && back === far ? [toward(ahead, mirrors ? 'var(--offset)' : 'abs(var(--offset))', far)] : [toward(ahead, 'max(0, var(--offset))', far), toward(behind ?? (mirrors ? `-1 * (${ahead})` : ahead), 'max(0, -1 * var(--offset))', back)];
        const middle = settles ? [`(${start})`] : [`(${start}) * max(0, 1 - abs(var(--offset)))`].slice(start === zero ? 1 : 0);
        return `(${[...middle, ...sides].join(' + ')})${flips ? ' * var(--inline-direction, 1)' : ''}`;
    };

const style = (options: typeof Options.Type, { toward = options, by = '--phase' }: { readonly toward?: typeof Options.Type; readonly by?: `--${string}` } = {}): Html.Style => {
    const sides = [options, toward];
    const blend = (read: (side: typeof Options.Type) => string) => `calc(${toward === options ? read(options) : `(${read(options)}) * (1 - var(${by})) + (${read(toward)}) * var(${by})`})`;
    const given = <Name extends keyof typeof TERMS>(names: readonly Name[]) => names.filter((name) => sides.some(({ front, next, previous }) => [front, next, previous].some((place) => place?.[name] !== undefined)));
    const calls = (names: readonly Exclude<keyof typeof TERMS, (typeof AXES)[number] | 'opacity'>[]) => given(names).map((name) => `${name}(${blend(placed(name))})`);
    const shift = (read: (axis: (typeof AXES)[number]) => (side: typeof Options.Type) => string) => `translate3d(${AXES.map((axis) => blend(read(axis))).join(', ')})`;
    const pivot =
        (sign: 1 | -1) =>
        (axis: (typeof AXES)[number]) =>
        ({ origin = {} }: typeof Options.Type) =>
            origin[axis] === undefined ? '0px' : `${sign} * (${origin[axis]})${TERMS[axis].flips ? ' * var(--inline-direction, 1)' : ''}`;
    const around = (sign: 1 | -1) => (sides.some(({ origin }) => origin !== undefined) ? [shift(pivot(sign))] : []);
    const turns = given(['rotateX', 'rotateY', 'rotateZ']);
    const facing = sides.some(({ upright }) => upright) ? turns.toReversed().map((name) => `${name}(${blend((side) => `${side.upright === true ? -1 : 0} * ${placed(name)(side)}`)})`) : [];
    return {
        transform: [...(given(AXES).length > 0 ? [shift(placed)] : []), ...around(1), ...calls(turns), ...around(-1), ...facing, ...calls(['scale'])].join(' '),
        filter: calls(['brightness', 'saturate', 'blur']).join(' '),
        opacity: given(['opacity'])
            .map((name) => blend(placed(name)))
            .join(''),
    };
};

const Formation = Object.assign(Options, { style });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Formation };
