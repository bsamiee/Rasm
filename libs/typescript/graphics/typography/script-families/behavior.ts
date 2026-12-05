import { Effect, type Option, Schema } from 'effect';
import type { Justification } from '#/composition/justification';
import type { Kerning } from '#/composition/kerning';
import type { TypographyError } from '#/font/error';
import type { Face } from '#/font/face';
import { latinKerning } from '#/script-families/latin';
import { Joining } from '#/script-families/perso-arabic/joining';
import { KashidaJustification } from '#/script-families/perso-arabic/kashida';
import type { ScriptFamily } from '#/script-families/script-family';
import type { Profile } from '#/shaping/profile';
import type { Span } from '#/shaping/span';
import type { TextStyle } from '#/style/text';

// --- [TYPES] ---------------------------------------------------------------------------

interface Mechanism {
    readonly capacity: number;
    readonly continuous: boolean;
    readonly take: (justification: Justification, amount: number) => Justification;
}
interface JustificationBehavior {
    readonly mechanism: string;
    readonly prepare: (justification: Justification) => Justification;
    readonly ranks: (style: TextStyle) => readonly number[];
    readonly mechanisms: (justification: Justification, rank: number) => readonly Mechanism[];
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
    'perso-arabic': { joins: Joining.find, justification: KashidaJustification, kerning: Joining.kerning },
};
const kerningSettings = { joins: Joining.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed(Joining.make({})))) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Behavior, behaviors, type Calibration, type JustificationBehavior, type KerningBehavior, kerningSettings, type Mechanism, type Pair, type Unit };
