import type { RecordFields } from '@rasm/records/fields';
import { Match, Option, Predicate, type Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const schemaOptions = ({ control, text }: RecordFields<Record.ReadonlyRecord<string, unknown>>[string]): readonly { readonly value: unknown; readonly label: string }[] | undefined => {
    const decode = Schema.decodeUnknownOption(text);
    return Match.value(control).pipe(
        Match.tag('Choice', ({ options }) => options.flatMap(({ value, title }) => Option.toArray(Option.map(decode(value), (option) => ({ value: option, label: title }))))),
        Match.tag('Choices', ({ options }) => options.flatMap(({ value, title }) => Option.match(Option.filter(decode([value]), Predicate.isIterable), { onNone: () => [], onSome: (items) => [...items].map((option) => ({ value: option, label: title })) }))),
        Match.orElse(() => undefined),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { schemaOptions };
