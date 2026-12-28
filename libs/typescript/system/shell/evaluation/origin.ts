import { Data, type HashSet, type Option } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Origin = Data.TaggedEnum<{
    Ambiguous: object;
    Arithmetic: object;
    Braces: object;
    Bytes: object;
    Command: { readonly name: Option.Option<string> };
    Failure: object;
    Glob: { readonly text: string };
    Home: { readonly user: Option.Option<string> };
    Input: object;
    Literal: object;
    Recursion: object;
    Script: object;
    Substitution: { readonly programs: readonly string[] };
    Unsupported: object;
    Variable: { readonly name: string; readonly origins: HashSet.HashSet<Origin> };
}>;
const Origin = Data.taggedEnum<Origin>();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Origin };
