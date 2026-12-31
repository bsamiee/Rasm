import { CodePointSetData, JoiningGroup, JoiningType } from '@rasm/icu/icu4x';
import { Array, Data, Function, Struct } from 'effect';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const REACHES = { following: new Set([JoiningType.DualJoining, JoiningType.LeftJoining, JoiningType.JoinCausing]), preceding: new Set([JoiningType.DualJoining, JoiningType.RightJoining, JoiningType.JoinCausing]) } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class CursiveJoin extends Data.Class<{ readonly span: Span; readonly letters: readonly { readonly offset: number; readonly group: JoiningGroup }[] }> {
    static readonly #characters = new Map<string, ReturnType<typeof describe>>();

    static readonly of = (text: string, range: Span = Span.of(text)): readonly CursiveJoin[] => {
        const [, characterJoins] = Array.mapAccum(range.slice(text), { offset: range.start, join: 0, open: false, previous: JoiningType.NonJoining }, ({ offset, join, open, previous }, character) => {
            const { type, transparent, joining, group } = CursiveJoin.#characters.getOrInsertComputed(character, describe);
            const continuing = open && (transparent || (REACHES.following.has(previous) && REACHES.preceding.has(type)));
            const own = continuing ? join : join + 1;
            const end = offset + character.length;
            return [{ offset: end, join: own, open: continuing || joining, previous: transparent ? previous : type }, continuing || joining ? [{ join: own, span: Span.between(offset, end), letters: Array.fromNullishOr(group).map((joiningGroup) => ({ offset, group: joiningGroup })) }] : []] as const;
        });
        return Array.match(characterJoins.flat(), { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => left.join === right.join) }).map((parts) => new CursiveJoin({ span: Span.hull(Array.map(parts, Struct.get('span'))), letters: parts.flatMap(Struct.get('letters')) }));
    };

    static readonly groups = Function.memoize((names: readonly string[]): ReadonlySet<JoiningGroup> => new Set(names.flatMap((name) => Array.fromNullishOr(JoiningGroup.tryFromStr(name)))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = (character: string) => {
    const codePoint = character.codePointAt(0) ?? 0;
    const type = JoiningType.forChar(codePoint);
    const joining = REACHES.following.has(type) || REACHES.preceding.has(type);
    return { type, joining, transparent: type === JoiningType.Transparent, group: joining && !CodePointSetData.joinControlForChar(codePoint) ? JoiningGroup.forChar(codePoint) : undefined };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CursiveJoin };
