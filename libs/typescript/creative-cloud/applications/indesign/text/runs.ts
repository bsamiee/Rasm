import { Unmatched } from '@rasm/matching';
import { HostError } from '@rasm/object-model/host-object';
import { Reference } from '@rasm/object-model/specifier';
import type { Text, TextDefault } from 'adobe:indesign';
import { Array, Effect, Option, Predicate, Struct } from 'effect';
import { InDesign } from '#/scripting/application';
import { reference, referenceUnsafe } from '#/scripting/specifiers';

// --- [OPERATIONS] ----------------------------------------------------------------------

const textOf = (found: unknown) =>
    InDesign.use(({ domObject, textContainer, text, textDefault }) => {
        const target: unknown = text(found) || textDefault(found) || !textContainer(found) ? found : found.texts.item(0);
        return text(target) || textDefault(target) ? Effect.succeed(target) : Unmatched.of({ subject: 'text', query: Option.map(Option.liftPredicate(found, domObject), (each) => each.toSpecifier()) });
    });
const textRange = (target: Text | TextDefault) => InDesign.use(({ text }) => (text(target) ? Effect.succeed(target) : Unmatched.of({ subject: 'text range', query: Option.some(target.toSpecifier()) })));
const runs = Effect.fn('runs')(function* (target: Text | TextDefault) {
    const { text, textContainer } = yield* InDesign;
    if (!text(target)) {
        return yield* Effect.try({ try: () => ({ ...Struct.pick(referenceUnsafe(target), Struct.keys(Reference.fields)), start: 0, length: 0, runs: [{ text: '', font: target.appliedFont.name, axes: target.designAxes }] }), catch: HostError.refused(`applied font of ${target.toSpecifier()}`) });
    }
    const container = target.parent;
    const whole = yield* textContainer(container) ? Effect.succeed(container.texts.item(0)) : Unmatched.of({ subject: 'text container', query: Option.some(target.toSpecifier()) });
    const ranges = yield* Effect.try({
        try: () => Array.map(whole.textStyleRanges.everyItem().getElements(), (run) => ({ text: Predicate.isString(run.contents) ? run.contents : '\n'.repeat(run.length), font: run.appliedFont.name, axes: run.designAxes })),
        catch: HostError.refused(`style ranges of ${whole.toSpecifier()}`),
    });
    return { ...Struct.pick(yield* reference(container), Struct.keys(Reference.fields)), start: target.index, length: target.length, runs: ranges };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { runs, textOf, textRange };
