import { Effect, Schema } from 'effect';
import type { JustificationBehavior } from '#/composition/justification';
import type { KerningBehavior } from '#/composition/kerning';
import { latinKerning } from '#/script-families/latin';
import { JoinKerning, joinKerning, joins } from '#/script-families/perso-arabic/joining';
import { kashidaJustification } from '#/script-families/perso-arabic/kashida';
import type { ScriptFamily } from '#/script-families/script-family';
import type { Span } from '#/shaping/segmentation';

// --- [TYPES] ---------------------------------------------------------------------------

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

export { type Behavior, behaviors, kerningSettings };
