import { HostError } from '@rasm/object-model/host-object';
import { Reference } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/unmatched';
import type { Text, TextDefault, TextStyleRange } from 'adobe:indesign';
import { Effect, Option, Predicate, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { reference, referenceUnsafe } from '#/scripting/specifiers';
import { TextSettings } from '#/text/settings';

// --- [OPERATIONS] ----------------------------------------------------------------------

const textOf = (found: unknown) =>
    InDesign.use(({ domObject, textContainer, text, textDefault }) => {
        const target: unknown = text(found) || textDefault(found) || !textContainer(found) ? found : found.texts.item(0);
        return text(target) || textDefault(target) ? Effect.succeed(target) : Unmatched.of({ subject: 'text', query: Option.map(Option.liftPredicate(found, domObject), (each) => each.toSpecifier()) });
    });
const textRange = (target: Text | TextDefault) => InDesign.use(({ text }) => (text(target) ? Effect.succeed(target) : Unmatched.of({ subject: 'text range', query: Option.some(target.toSpecifier()) })));
const styleRun = Effect.fnUntraced(function* (range: TextStyleRange | TextDefault, contents: () => string) {
    const settings = yield* TextSettings.read(range);
    return yield* Effect.try({ try: () => ({ text: contents(), font: range.appliedFont.name, axes: range.designAxes, pointSize: range.pointSize, settings }), catch: HostError.refused(`contents and font of ${range.toSpecifier()}`) });
});
const runs = Effect.fn('runs')(function* (target: Text | TextDefault) {
    const { text, textContainer } = yield* InDesign;
    if (!text(target)) {
        return { ...Struct.pick(yield* Effect.try({ try: () => referenceUnsafe(target), catch: HostError.refused(`reference of ${target.toSpecifier()}`) }), Struct.keys(Reference.fields)), start: 0, length: 0, runs: [yield* styleRun(target, () => '')] };
    }
    const container = target.parent;
    const whole = yield* textContainer(container) ? Effect.succeed(container.texts.item(0)) : Unmatched.of({ subject: 'text container', query: Option.some(target.toSpecifier()) });
    const ranges = yield* Effect.try({ try: () => whole.textStyleRanges.everyItem().getElements(), catch: HostError.refused(`style ranges of ${whole.toSpecifier()}`) });
    const styled = yield* Effect.forEach(ranges, (range) => styleRun(range, () => (Predicate.isString(range.contents) ? range.contents : '\n'.repeat(range.length))));
    return { ...Struct.pick(yield* reference(container), Struct.keys(Reference.fields)), start: target.index, length: target.length, runs: styled };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runs, textOf, textRange };
