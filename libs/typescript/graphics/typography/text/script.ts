import { Array, Function, Match, Option, pipe, Predicate, Record, Schema, Struct, Tuple } from 'effect';
import { BidiMirroringGlyph, BidiPairedBracketType, CodePointMapData16, CodePointMapData8, CodePointSetData, EastAsianWidth, GeneralCategoryGroup, JoiningType, LineBreak, Script, ScriptWithExtensions } from 'icu';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTENSIONS = new ScriptWithExtensions().asBorrowed;
const LETTERS = CodePointSetData.createGeneralCategoryGroup(GeneralCategoryGroup.letter());
const UNRESOLVED = new Set([Script.Common, Script.Inherited, Script.Unknown]);
const WIDE = new Set([EastAsianWidth.Wide, EastAsianWidth.Fullwidth]);
const SPACINGS = {
    block: [CodePointMapData8.createEastAsianWidth(), EastAsianWidth.Wide],
    clustered: [CodePointMapData8.createLineBreak(), LineBreak.ComplexContext],
    cursive: [CodePointMapData8.createJoiningType(), JoiningType.DualJoining],
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class ScriptRun extends Schema.Class<ScriptRun, { readonly brand: unique symbol }>('ScriptRun')({
    span: Span,
    code: Schema.String.check(Schema.isPattern(/^[A-Z][a-z]{3}$/u)),
    spacing: Schema.Literals([...Struct.keys(SPACINGS), 'other']),
}) {
    static readonly #spacing = Function.memoize((script: Script) => {
        const ranges = Array.unfold(CodePointMapData16.createScript().iterRangesForValue(script.toIntegerValue()), (iterator) => {
            const range = iterator.next();
            return range.done ? Option.none() : Option.some([range, iterator] as const);
        });
        return pipe(
            SPACINGS,
            Record.findFirst(([property, value]) => !UNRESOLVED.has(script) && ranges.flatMap(({ start, end }) => Array.range(start, end)).some((codePoint) => LETTERS.contains(codePoint) && property.get(codePoint) === value.toIntegerValue())),
            Option.match({ onNone: () => 'other' as const, onSome: Tuple.get(0) }),
        );
    });
    static readonly of = (text: string, within: Span = Span.of(text)): Array.NonEmptyReadonlyArray<ScriptRun> => {
        const [held, closed] = Array.mapAccum(within.slice(text), { start: within.start, at: within.start, current: Array.empty<Script>(), script: Script.Common, brackets: Array.empty<{ readonly opener: number; readonly script: Option.Option<Script> }>() }, (state, character) => {
            const codePoint = character.codePointAt(0) ?? 0;
            const bracket = BidiMirroringGlyph.forChar(codePoint);
            const paired = bracket.pairedBracketType === BidiPairedBracketType.Close ? Array.findLastIndex(state.brackets, ({ opener }) => opener === bracket.mirroringGlyph) : Option.none();
            const own = Script.forChar(codePoint);
            const offered = pipe(
                paired,
                Option.flatMap((index) => Array.getUnsafe(state.brackets, index).script),
                Option.filter((script) => !UNRESOLVED.has(script)),
                Option.map(Array.of),
                Option.orElse(() => Option.liftPredicate(state.current, (current) => (Predicate.isTupleOf(current, 1) && EXTENSIONS.hasScript(codePoint, current[0].toIntegerValue())) || (UNRESOLVED.has(own) && EXTENSIONS.hasScript(codePoint, own.toIntegerValue())))),
                Option.getOrElse(() => {
                    const extensions = EXTENSIONS.getScriptExtensionsVal(codePoint);
                    const listed = Array.getSomes(Array.makeBy(extensions.count, (index) => Option.flatMapNullishOr(Option.fromNullishOr(extensions.scriptAt(index)), Script.fromIntegerValue))).filter((script) => !UNRESOLVED.has(script));
                    return Match.value({ resolved: !UNRESOLVED.has(own), shared: own === Script.Common && listed.length > 1 }).pipe(
                        Match.when({ resolved: true }, () => Array.dedupe(Array.prepend(listed, own))),
                        Match.when({ shared: true }, () => listed),
                        Match.orElse(() => Array.empty<Script>()),
                    );
                }),
            );
            const against = Array.isReadonlyArrayEmpty(state.current) ? offered : state.current;
            const toward = Array.isReadonlyArrayEmpty(offered) ? against : offered;
            const kept = against.filter((script) => toward.includes(script));
            const breaking = Array.isReadonlyArrayNonEmpty(against) && Array.isReadonlyArrayEmpty(kept);
            const current = breaking ? offered : Array.dedupe([...Option.toArray(Array.findFirst([...Array.take(against, 1), ...Array.take(toward, 1)], (script) => kept.includes(script))), ...kept]);
            const remaining = Option.match(paired, { onNone: () => state.brackets, onSome: (index) => state.brackets.slice(0, index) });
            const fixed = breaking ? remaining.map((entry) => ({ ...entry, script: Option.orElse(entry.script, () => Option.some(state.script)) })) : remaining;
            return [
                {
                    start: breaking ? state.at : state.start,
                    at: state.at + character.length,
                    current,
                    script: Option.getOrElse(Array.head(current), () => Script.Common),
                    brackets: bracket.pairedBracketType === BidiPairedBracketType.Open ? Array.takeRight(Array.append(fixed, { opener: codePoint, script: Option.none<Script>() }), 32) : fixed,
                },
                Option.liftPredicate({ start: state.start, end: state.at, script: state.script }, () => breaking),
            ] as const;
        });
        return Array.flatMap(Array.append(Array.getSomes(closed), { start: held.start, end: held.at, script: held.script }), ({ start, end, script }) => {
            const span = Span.make({ start, end });
            const code = script.shortName() ?? 'Zzzz';
            const spacing = ScriptRun.#spacing(script);
            const wide = spacing !== 'block' && Iterator.from(span.slice(text)).some((character) => WIDE.has(EastAsianWidth.forChar(character.codePointAt(0) ?? 0)));
            return Array.match(wide ? Span.graphemes(text, span) : [], {
                onEmpty: () => Array.of(ScriptRun.make({ span, code, spacing })),
                onNonEmpty: (graphemes) =>
                    Array.map(
                        Array.groupWith(
                            Array.map(graphemes, (grapheme) => ({ grapheme, spacing: WIDE.has(EastAsianWidth.forChar(text.codePointAt(grapheme.start) ?? 0)) ? ('block' as const) : spacing })),
                            (left, right) => left.spacing === right.spacing,
                        ),
                        (group) => ScriptRun.make({ span: Span.make({ start: Array.headNonEmpty(group).grapheme.start, end: Array.lastNonEmpty(group).grapheme.end }), code, spacing: Array.headNonEmpty(group).spacing }),
                    ),
            });
        });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptRun };
