import type { Effect, Option, Record } from 'effect';
import type { Kerning } from '#/composition/kerning';
import type { TypographyError } from '#/error';
import type { Face } from '#/font/face';
import { LatinKerning } from '#/script-families/latin';
import { Joining } from '#/script-families/perso-arabic/joining';
import type { ScriptFamily } from '#/script-families/script-family';
import type { Profile } from '#/shaping/profile';
import type { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

interface Unit {
    readonly span: Span;
    readonly word: Span;
    readonly face: Face;
}
interface Pair {
    readonly text: string;
    readonly preceding: Unit;
    readonly following: Unit;
    readonly left: Profile;
    readonly right: Profile;
    readonly side: 'left' | 'right';
    readonly stated: number;
    readonly scale: number;
}
interface Calibration {
    readonly fit: Option.Option<{ readonly pairs: number; readonly residual: number }>;
    readonly kern: (pair: Pair, settings: Kerning) => Option.Option<{ readonly kerning: number; readonly rise: number }>;
}
interface ScriptKerning {
    readonly units: (text: string, word: Span) => readonly Span[];
    readonly separators: RegExp;
    readonly calibrate: (face: Face) => Effect.Effect<Calibration, TypographyError>;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScriptKerning: Record.ReadonlyRecord<typeof ScriptFamily.Type, ScriptKerning> = {
    latin: LatinKerning,
    'perso-arabic': Joining.kerning,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptKerning };
