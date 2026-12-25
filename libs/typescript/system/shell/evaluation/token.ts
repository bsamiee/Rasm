import { Data, type HashSet } from 'effect';
import type { Origin } from '#/evaluation/origin';

// --- [TYPES] ---------------------------------------------------------------------------

type Token = Data.TaggedEnum<{
    Text: { readonly text: string; readonly quoted: boolean; readonly split: boolean; readonly glob: boolean; readonly secret: boolean };
    Unknown: { readonly origins: HashSet.HashSet<Origin>; readonly certain: boolean; readonly many: boolean };
    Items: { readonly items: readonly string[]; readonly spread: boolean };
    Break: { readonly split: boolean };
}>;
const Token = Data.taggedEnum<Token>();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Token };
