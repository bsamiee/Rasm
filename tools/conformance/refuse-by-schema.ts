import { Ajv, type SchemaObject } from 'ajv';
import { Formatter, Option, Predicate } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuseBySchema = (schema: SchemaObject, subject: string) => {
    const validate = new Ajv({ strict: false, allErrors: true, verbose: true }).compile(schema);
    return (value: unknown): Option.Option<string> =>
        validate(value) ? Option.none() : Option.some((validate.errors ?? []).map(({ instancePath, message, data }) => `${subject}${instancePath} ${message}${Predicate.isObjectOrArray(data) ? '' : `, found ${Formatter.formatJson(data)}`}`).join(', '));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { refuseBySchema };
