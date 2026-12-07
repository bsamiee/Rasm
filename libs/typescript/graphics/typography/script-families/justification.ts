import type { Record } from 'effect';
import type { Justification } from '#/composition/justification';
import { ArabicJoins } from '#/script-families/perso-arabic/joins';
import { KashidaJustification } from '#/script-families/perso-arabic/kashida';
import type { ScriptFamily } from '#/script-families/script-family';
import { Span } from '#/text/span';
import type { TextStyle } from '#/text/style';

// --- [TYPES] ---------------------------------------------------------------------------

interface Mechanism {
    readonly capacity: number;
    readonly continuous: boolean;
    readonly take: (justification: Justification, amount: number) => Justification;
}
interface ScriptJustification {
    readonly mechanism: string;
    readonly joins: (text: string) => readonly Span[];
    readonly prepare: (justification: Justification) => Justification;
    readonly ranks: (style: TextStyle) => readonly number[];
    readonly mechanisms: (justification: Justification, rank: number) => readonly Mechanism[];
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScriptJustification: Record.ReadonlyRecord<typeof ScriptFamily.Type, ScriptJustification | undefined> = {
    latin: undefined,
    'perso-arabic': { ...KashidaJustification, joins: (text) => Span.words(text).flatMap((word) => ArabicJoins.find(text, word)) },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptJustification };
