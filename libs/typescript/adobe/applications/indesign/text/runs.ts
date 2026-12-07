import { Unmatched } from '@rasm/search/errors';
import type { Text, TextDefault } from 'adobe:indesign';
import { Effect, Option } from 'effect';
import { InDesign } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const textOf = (found: unknown) =>
    InDesign.use(({ domObject, textContainer, text, textDefault }) => {
        const target: unknown = text(found) || textDefault(found) || !textContainer(found) ? found : found.texts.item(0);
        return text(target) || textDefault(target) ? Effect.succeed(target) : Unmatched.of({ subject: 'text', query: Option.map(Option.liftPredicate(found, domObject), (each) => each.toSpecifier()) });
    });
const textRange = (target: Text | TextDefault) => InDesign.use(({ text }) => (text(target) ? Effect.succeed(target) : Unmatched.of({ subject: 'text range', query: Option.some(target.toSpecifier()) })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { textOf, textRange };
