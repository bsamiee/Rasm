import { Schema, SchemaTransformation } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const CauseError = <E extends { readonly _tag: string; readonly message: string }>(Class: new (message?: string) => E) => {
    const { _tag } = new Class();
    return Schema.instanceOf(Class, {
        expected: _tag,
        toCodecJson: () => Schema.link<E>()(Schema.TaggedStruct(_tag, { message: Schema.String }), SchemaTransformation.transform({ decode: ({ message }) => new Class(message), encode: ({ message }) => ({ _tag, message }) })),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CauseError };
