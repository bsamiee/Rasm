import { Effect, type Option, Schema } from 'effect';
import type { Measured } from '#/composition/justification';
import type { Kerning } from '#/composition/kerning';
import type { TypographyError } from '#/font/error';
import type { Face } from '#/font/face';
import { latinKerning } from '#/script-families/latin';
import { JoinKerning, joinKerning, joins } from '#/script-families/perso-arabic/joining';
import { kashidaJustification } from '#/script-families/perso-arabic/kashida';
import type { ScriptFamily } from '#/script-families/script-family';
import type { Profile } from '#/shaping/profile';
import type { Span } from '#/shaping/segmentation';
import type { TextStyle } from '#/style/text';

// --- [TYPES] ---------------------------------------------------------------------------

interface Mechanism {
    readonly capacity: number;
    readonly continuous: boolean;
    readonly take: (measured: Measured, amount: number) => Measured;
}
interface JustificationBehavior {
    readonly mechanism: string;
    readonly prepared: (measured: Measured) => Measured;
    readonly ranks: (style: TextStyle) => readonly number[];
    readonly mechanisms: (measured: Measured, rank: number) => readonly Mechanism[];
}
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
interface KerningBehavior {
    readonly units: (text: string, word: Span) => readonly Span[];
    readonly separators: RegExp;
    readonly calibrate: (face: Face) => Effect.Effect<Calibration, TypographyError>;
}
interface Behavior {
    readonly joins?: (text: string, word: Span) => readonly Span[];
    readonly justification?: JustificationBehavior;
    readonly kerning: KerningBehavior;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const behaviors: Readonly<Record<typeof ScriptFamily.Type, Behavior>> = {
    latin: { kerning: latinKerning },
    'perso-arabic': { joins, justification: kashidaJustification, kerning: joinKerning },
};
const kerningSettings = { joins: JoinKerning.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.sync(() => JoinKerning.make({})))) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Behavior, behaviors, type Calibration, type JustificationBehavior, type KerningBehavior, kerningSettings, type Mechanism, type Pair, type Unit };
