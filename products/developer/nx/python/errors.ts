import { Record, Schema, String, Struct } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class PythonError extends Schema.TaggedError<PythonError, { readonly brand: unique symbol }>()('PythonError', {
    reason: Schema.TaggedUnion({
        Undecodable: { files: Schema.NonEmptyArray(Schema.String) },
        Unconvertible: { form: Schema.Literals(['SemVer', 'PEP 440']) },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: PythonError['reason'], subject: string) => (cause?: unknown) => PythonError.make({ reason, subject, ...(cause !== undefined && { cause }), message: [subject, String.toLowerCase(reason._tag), ...Record.values(Struct.omit(reason, ['_tag']))].join(' ') });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { PythonError };
