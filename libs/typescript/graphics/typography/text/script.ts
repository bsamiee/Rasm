import { Array, Match, Option, Schema, Struct } from 'effect';
import { BidiMirroringGlyph, BidiPairedBracketType, CodePointMapData8, EastAsianWidth, JoiningType, LineBreak, Script, ScriptWithExtensions } from 'icu';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Resolved = { readonly script: Script; readonly codePoint: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const EXTENSIONS = new ScriptWithExtensions().asBorrowed;
const UNRESOLVED = new Set([Script.Common, Script.Inherited]);
const BLOCK = new Set([EastAsianWidth.Wide, EastAsianWidth.Fullwidth]);
const CURSIVE = new Set(
    Array.unfold(CodePointMapData8.createJoiningType().iterRangesForValue(JoiningType.DualJoining.toIntegerValue()), (ranges) => {
        const next = ranges.next();
        return next.done ? Option.none() : Option.some([Array.range(next.start, next.end), ranges] as const);
    })
        .flat()
        .map((codePoint) => Script.forChar(codePoint)),
);

// --- [MODELS] --------------------------------------------------------------------------

const Spacing = Schema.Literals(['block', 'clustered', 'cursive', 'other']);
class ScriptRun extends Schema.Class<ScriptRun, { readonly brand: unique symbol }>('ScriptRun')({
    span: Span,
    code: Schema.String.check(Schema.isPattern(/^[A-Z][a-z]{3}$/u)),
    spacing: Spacing,
}) {
    static readonly Spacing = Spacing;
    static readonly of = (text: string, within: Span = Span.of(text)): readonly ScriptRun[] => {
        const [held, closed] = Array.mapAccum(within.slice(text), { start: within.start, at: within.start, resolved: Option.none<Resolved>(), opened: Array.empty<{ readonly closing: number; readonly resolved: Option.Option<Resolved> }>() }, (state, character) => {
            const codePoint = character.codePointAt(0) ?? 0;
            const own = { script: Script.forChar(codePoint), codePoint };
            const bracket = BidiMirroringGlyph.forChar(codePoint);
            const pairs = bracket.pairedBracketType === BidiPairedBracketType.Close ? Array.findLastIndex(state.opened, ({ closing }) => closing === codePoint) : Option.none();
            const taken = Option.match(pairs, { onNone: () => own, onSome: (index) => Option.getOrElse(Array.getUnsafe(state.opened, index).resolved, () => own) });
            const continues = UNRESOLVED.has(taken.script) || Option.exists(state.resolved, ({ script }) => script === taken.script || EXTENSIONS.hasScript(codePoint, script.toIntegerValue()));
            const breaking = !continues && Option.isSome(state.resolved);
            const resolved = continues ? Option.orElse(state.resolved, () => Option.liftPredicate(taken, ({ script }) => !UNRESOLVED.has(script))) : Option.some(taken);
            const opened = Option.match(pairs, {
                onNone: () => (bracket.pairedBracketType === BidiPairedBracketType.Open ? Array.append(state.opened, { closing: bracket.mirroringGlyph ?? codePoint, resolved }) : state.opened),
                onSome: (index) => state.opened.slice(0, index),
            });
            return [{ start: breaking ? state.at : state.start, at: state.at + character.length, resolved, opened }, Option.liftPredicate({ span: Span.make({ start: state.start, end: state.at }), resolved: state.resolved }, () => breaking)] as const;
        });
        return [...Array.getSomes(closed), { span: Span.make({ start: held.start, end: held.at }), resolved: held.resolved }]
            .filter(({ span }) => span.length > 0)
            .map(({ span, resolved }) => {
                const codePoint = Option.match(resolved, { onNone: () => text.codePointAt(span.start) ?? 0, onSome: Struct.get('codePoint') });
                const script = Script.forChar(codePoint);
                return ScriptRun.make({
                    span,
                    code: script.shortName() ?? 'Zzzz',
                    spacing: Match.value({ wide: BLOCK.has(EastAsianWidth.forChar(codePoint)), complex: LineBreak.forChar(codePoint) === LineBreak.ComplexContext, cursive: CURSIVE.has(script) }).pipe(
                        Match.when({ wide: true }, () => 'block' as const),
                        Match.when({ complex: true }, () => 'clustered' as const),
                        Match.when({ cursive: true }, () => 'cursive' as const),
                        Match.orElse(() => 'other' as const),
                    ),
                });
            });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptRun };
