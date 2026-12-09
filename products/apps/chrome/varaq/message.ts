import { Data } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Message = Data.TaggedEnum<{
    Ready: { readonly key: string };
    Opened: { readonly key: string; readonly host: number; readonly by: number; readonly held: boolean };
    Thumbnails: { readonly key: string; readonly images: ReadonlyMap<string, Blob> };
    Step: { readonly by: number };
    Show: { readonly key: string; readonly seed: string; readonly count: number };
    Released: { readonly key: string };
    Close: { readonly key: string };
}>;

// --- [MODELS] --------------------------------------------------------------------------

const Message = Data.taggedEnum<Message>();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Message };
