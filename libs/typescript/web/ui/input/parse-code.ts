import { Digits } from '@rasm/intl/digits';

// --- [VALUES] --------------------------------------------------------------------------

const digits = '[0-9]';

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (source: string, { length, accept = digits, extract = false }: { readonly length: number; readonly accept?: string | undefined; readonly extract?: boolean }): string => {
    const acceptedCharacter = new RegExp(`^${accept}$`, 'v');
    const text = [...source].map((character) => [character, Digits.fold(character), character.toUpperCase(), character.toLowerCase()].find((form) => acceptedCharacter.test(form)) ?? character).join('');
    const separators = extract && text.length > length ? [String.raw`\p{P}*`, String.raw`[^\p{L}\p{N}]*`] : [];
    const candidates = separators.flatMap((separator) => text.match(new RegExp(String.raw`(?<!\p{L}|\p{N}\p{P}?)${accept}(?:${separator}${accept}){${length - 1}}(?!\p{L}|\p{P}?\p{N})`, 'gv')) ?? []);
    return [...(candidates.find((candidate) => /\p{N}/v.test(candidate)) ?? candidates[0] ?? text)]
        .filter((character) => acceptedCharacter.test(character))
        .slice(0, length)
        .join('');
};

const parseCode = Object.assign(read, { digits });

// --- [EXPORTS] -------------------------------------------------------------------------

export { parseCode };
