import { CodePointSetData, JoiningGroup, JoiningType } from '@rasm/icu/icu4x';
import { Array, Data, Effect, Option, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const REACHES = { following: new Set([JoiningType.DualJoining, JoiningType.LeftJoining, JoiningType.JoinCausing]), preceding: new Set([JoiningType.DualJoining, JoiningType.RightJoining, JoiningType.JoinCausing]) } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class CursiveJoin extends Data.Class<{ readonly span: Span; readonly letters: readonly { readonly at: number; readonly group: JoiningGroup }[] }> {
    static readonly #characters = new Map<string, ReturnType<typeof describe>>();
    static readonly Group = Schema.String.pipe(
        Schema.decodeTo(Schema.instanceOf(JoiningGroup), {
            decode: SchemaGetter.transformEffect((name: string, options) => Option.fromNullishOr(JoiningGroup.tryFromStr(name)).pipe(Effect.fromOption(() => new SchemaIssue.InvalidValue({ expected: 'ICU joining group' }, name, options)))),
            encode: SchemaGetter.transform((group: JoiningGroup) => group.value),
        }),
    );
    static readonly of = (text: string, within: Span = Span.of(text)): readonly CursiveJoin[] => {
        const [, joined] = Array.mapAccum(within.slice(text), { at: within.start, join: 0, open: false, previous: JoiningType.NonJoining }, ({ at, join, open, previous }, character) => {
            const { type, transparent, joining, group } = CursiveJoin.#characters.getOrInsertComputed(character, describe);
            const continuing = open && (transparent || (REACHES.following.has(previous) && REACHES.preceding.has(type)));
            const own = continuing ? join : join + 1;
            const end = at + character.length;
            return [{ at: end, join: own, open: continuing || joining, previous: transparent ? previous : type }, continuing || joining ? [{ join: own, span: Span.between(at, end), letters: Array.fromNullishOr(group).map((held) => ({ at, group: held })) }] : []] as const;
        });
        return Array.match(joined.flat(), { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => left.join === right.join) }).map((parts) => new CursiveJoin({ span: Span.hull(Array.map(parts, Struct.get('span'))), letters: parts.flatMap(Struct.get('letters')) }));
    };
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
