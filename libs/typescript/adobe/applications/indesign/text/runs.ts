import { Unmatched } from '@rasm/search/errors';
import { Effect, Option } from 'effect';
import { InDesign } from '#/scripting/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const textOf = (found: unknown) => {
    const target: unknown = InDesign.text(found) || InDesign.textDefault(found) || !InDesign.textContainer(found) ? found : found.texts.item(0);
    return InDesign.text(target) || InDesign.textDefault(target) ? Effect.succeed(target) : Unmatched.of({ subject: 'text', query: Option.map(Option.liftPredicate(found, InDesign.domObject), (each) => each.toSpecifier()) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { textOf };
