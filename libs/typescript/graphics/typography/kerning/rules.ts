import type { Effect, Option, Record } from 'effect';
import type { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import { JoinKerning } from '#/kerning/joins';
import { LetterKerning } from '#/kerning/letters';
import type { OpticalKerning } from '#/kerning/optical';
import type { Profile } from '#/kerning/profile';
import type { ScriptFamily } from '#/text/script-family';
import type { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

interface Unit {
    readonly span: Span;
    readonly word: Span;
    readonly face: Face;
}
interface ScriptKerning {
    readonly units: (text: string, word: Span) => readonly Span[];
    readonly separators: RegExp;
    readonly calibrate: (face: Face) => Effect.Effect<
        {
            readonly fit: Option.Option<{ readonly pairs: number; readonly residual: number }>;
            readonly kern: (
                pair: { readonly text: string; readonly preceding: Unit; readonly following: Unit; readonly left: Profile; readonly right: Profile; readonly side: 'left' | 'right'; readonly stated: number; readonly scale: number },
                settings: OpticalKerning,
            ) => Option.Option<{ readonly kerning: number; readonly rise: number }>;
        },
        TypographyError
    >;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScriptKerning: Record.ReadonlyRecord<ScriptFamily, ScriptKerning> = {
    latin: LetterKerning,
    'perso-arabic': JoinKerning.kerning,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptKerning };
