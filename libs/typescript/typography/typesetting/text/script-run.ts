import { BidiMirroringGlyph, BidiPairedBracketType, CodePointMapData16, CodePointMapData8, CodePointSetData, EastAsianWidth, GeneralCategoryGroup, JoiningType, LineBreak, Script, ScriptWithExtensions } from '@rasm/icu/icu4x';
import { Array, Data, Function, Option, pipe, Record, Struct, Tuple } from 'effect';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const EXTENSIONS = new ScriptWithExtensions().asBorrowed;
const LETTERS = CodePointSetData.createGeneralCategoryGroup(GeneralCategoryGroup.letter());
const SCRIPTS = CodePointMapData16.createScript();
const SPACINGS = { block: [CodePointMapData8.createEastAsianWidth(), EastAsianWidth.Wide], clustered: [CodePointMapData8.createLineBreak(), LineBreak.ComplexContext], cursive: [CodePointMapData8.createJoiningType(), JoiningType.DualJoining] } as const;
const UNRESOLVED = new Set([Script.Common, Script.Inherited, Script.Unknown]);
const WIDE = new Set([EastAsianWidth.Wide, EastAsianWidth.Fullwidth]);

// --- [TYPES] ---------------------------------------------------------------------------

class ScriptRun extends Data.Class<{ readonly span: Span; readonly code: string; readonly spacing: keyof typeof SPACINGS | 'other' }> {
    static readonly #characters = new Map<string, ReturnType<typeof describe>>();

    static readonly of = (text: string, range: Span = Span.of(text)): Array.NonEmptyReadonlyArray<ScriptRun> => {
        const [last, closed] = Array.mapAccum(range.slice(text), { start: range.start, offset: range.start, current: Array.empty<Script>(), script: Script.Common, brackets: Array.empty<{ readonly opener: number; readonly script: Option.Option<Script> }>() }, (state, character) => {
            const { codePoint, scripts, neutral, explicitScripts, type, mirror } = ScriptRun.#characters.getOrInsertComputed(character, describe);
            const paired = type === BidiPairedBracketType.Close ? Array.findLastIndex(state.brackets, ({ opener }) => opener === mirror) : Option.none();
            const offered = paired.pipe(
                Option.flatMap((index) => Array.getUnsafe(state.brackets, index).script),
                Option.filter((script) => !UNRESOLVED.has(script)),
                Option.match({ onNone: () => (neutral || (state.current.length === 1 && state.current.every((script) => scripts.includes(script))) ? state.current : explicitScripts), onSome: Array.of }),
            );
            const against = Array.isReadonlyArrayEmpty(state.current) ? offered : state.current;
            const toward = Array.isReadonlyArrayEmpty(offered) ? against : offered;
            const sharedScripts = against.filter((script) => toward.includes(script));
            const breaking = Array.isReadonlyArrayNonEmpty(against) && Array.isReadonlyArrayEmpty(sharedScripts);
            const current = breaking ? offered : Array.dedupe([...[...against.slice(0, 1), ...toward.slice(0, 1)].filter((script) => sharedScripts.includes(script)).slice(0, 1), ...sharedScripts]);
            const remaining = Option.match(paired, { onNone: () => state.brackets, onSome: (index) => state.brackets.slice(0, index) });
            const open = breaking ? remaining.map((bracket) => ({ ...bracket, script: Option.orElseSome(bracket.script, () => state.script) })) : remaining;
            return [
                { start: breaking ? state.offset : state.start, offset: state.offset + character.length, current, script: current[0] ?? Script.Common, brackets: type === BidiPairedBracketType.Open ? [...open, { opener: codePoint, script: Option.none<Script>() }] : open },
                breaking ? [{ span: Span.between(state.start, state.offset), script: state.script }] : [],
            ] as const;
        });
        return Array.flatMap(Array.append(closed.flat(), { span: Span.between(last.start, last.offset), script: last.script }), ({ span, script }) => {
            const spacing = ScriptRun.#spacing(script);
            const run = { code: script.shortName() ?? 'Zzzz' };
            const wide = spacing !== 'block' && Iterator.from(span.slice(text)).some((character) => ScriptRun.#characters.getOrInsertComputed(character, describe).wide);
            return Array.match(wide ? Span.graphemes(text, span) : [], {
                onEmpty: () => Array.of(new ScriptRun({ ...run, span, spacing })),
                onNonEmpty: (graphemes) =>
                    Array.map(
                        Array.groupWith(
                            Array.map(graphemes, (grapheme) => ({ span: grapheme, spacing: WIDE.has(EastAsianWidth.forChar(text.codePointAt(grapheme.start) ?? 0)) ? ('block' as const) : spacing })),
                            (left, right) => left.spacing === right.spacing,
                        ),
                        (group) => new ScriptRun({ ...run, span: Span.hull(Array.map(group, Struct.get('span'))), spacing: Array.headNonEmpty(group).spacing }),
                    ),
            });
        });
    };

    static readonly #spacing = Function.memoize((script: Script) =>
        pipe(
            SPACINGS,
            Record.findFirst(([property, value]) => !UNRESOLVED.has(script) && Iterator.from(SCRIPTS.iterRangesForValue(script.toIntegerValue())).some((codePoint) => LETTERS.contains(codePoint) && property.get(codePoint) === value.toIntegerValue())),
            Option.match({ onNone: () => 'other' as const, onSome: Tuple.get(0) }),
        ),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = (character: string) => {
    const codePoint = character.codePointAt(0) ?? 0;
    const own = Script.forChar(codePoint);
    const extensions = EXTENSIONS.getScriptExtensionsVal(codePoint);
    const scripts = Array.getSomes(Array.makeBy(extensions.count, (index) => Option.flatMapNullishOr(Option.fromNullishOr(extensions.scriptAt(index)), Script.fromIntegerValue)));
    const explicitScripts = Array.dedupe([own, ...scripts]).filter((script) => !UNRESOLVED.has(script));
    const { pairedBracketType, mirroringGlyph } = BidiMirroringGlyph.forChar(codePoint);
    return { codePoint, scripts, wide: WIDE.has(EastAsianWidth.forChar(codePoint)), neutral: UNRESOLVED.has(own) && scripts.includes(own), explicitScripts: !UNRESOLVED.has(own) || (own === Script.Common && explicitScripts.length > 1) ? explicitScripts : [], type: pairedBracketType, mirror: mirroringGlyph };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptRun };
