import { ColorSpace, type PlainColorObject } from 'colorjs.io/fn';
import { Boolean, Number, Option, Predicate } from 'effect';
import { Space } from '#/space';

// --- [TYPES] ---------------------------------------------------------------------------

type SpaceId = typeof Space.Id.Type;
type Coords = readonly [number | null, number | null, number | null];

interface ColorLike {
    readonly space: SpaceId;
    readonly coords: Coords;
    readonly alpha: number | null;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampUnit = Number.clamp({ minimum: 0, maximum: 1 });

const sanitizeCoord = (value: number | null | undefined): number | null => (Predicate.isNumber(value) && Number.Number.isFinite(value) ? value : null);

const sanitizeAlpha = (value: number | null | undefined): number | null =>
    Boolean.match(value === null, {
        onTrue: () => null,
        onFalse: () => (Predicate.isNumber(value) && Number.Number.isFinite(value) ? clampUnit(value) : 1),
    });

const sanitizeCoords = (coords: readonly (number | null | undefined)[]): Coords => [sanitizeCoord(coords[0]), sanitizeCoord(coords[1]), sanitizeCoord(coords[2])];

const toPlain = (color: ColorLike): PlainColorObject => {
    Space.ensureRegistered();
    return {
        space: ColorSpace.get(color.space),
        coords: [color.coords[0], color.coords[1], color.coords[2]],
        alpha: color.alpha,
    };
};

const fromPlain = (plain: PlainColorObject): ColorLike => ({
    space: Option.getOrElse(Space.resolve(plain.space.id), () => 'srgb' as const),
    coords: sanitizeCoords(plain.coords),
    alpha: sanitizeAlpha(plain.alpha),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Plain = {
    clampUnit,
    sanitizeCoord,
    sanitizeAlpha,
    sanitizeCoords,
    toPlain,
    fromPlain,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Plain };
