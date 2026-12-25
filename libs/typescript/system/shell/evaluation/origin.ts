import { Data, type HashSet, type Option } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Origin = Data.TaggedEnum<{
    Variable: { readonly name: string; readonly origins: HashSet.HashSet<Origin> };
    Substitution: { readonly programs: readonly string[] };
    Arithmetic: object;
    Home: { readonly user: Option.Option<string> };
    Command: { readonly name: Option.Option<string> };
    Failure: object;
    Glob: { readonly text: string };
    Braces: object;
    Bytes: object;
    Unsupported: object;
    Ambiguous: object;
    Input: object;
    Script: object;
    Recursion: object;
    Literal: object;
}>;
const Origin = Data.taggedEnum<Origin>();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Origin };
