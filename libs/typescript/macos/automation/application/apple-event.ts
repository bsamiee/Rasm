import { Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const Timestamp = Schema.String.check(Schema.isPattern(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/v));
const roman = new TextDecoder('macintosh').decode(Uint8Array.from({ length: 128 }, (_, index) => index + 128));
const descriptorType = Schema.String.check(
    Schema.makeFilter((text) => /^0x[\da-fA-F]{8}$/v.test(text) || (/^.{4}$/sv.test(text) && Array.from(text).every((character) => character.charCodeAt(0) < 128 || roman.includes(character))), { expected: 'four MacRoman characters or an eight-digit hexadecimal code' }),
);
const named = { name: Schema.String };
const descriptors = Schema.TaggedUnion({
    type: named,
    enumerator: named,
    date: { date: Timestamp },
    file: { url: Schema.String.check(Schema.isPattern(/^file:/iv)) },
    opaque: { type: descriptorType, data: Schema.String.check(Schema.isBase64()), value: Schema.optionalKey(Schema.String) },
});
const Form = Schema.Literals(['property', 'index', 'name', 'id', 'relative', 'range', 'test', 'whose']);

type AppleEventValue =
    | null
    | boolean
    | number
    | string
    | typeof descriptors.Type
    | readonly AppleEventValue[]
    | { readonly [name: string]: AppleEventValue; readonly _tag?: null }
    | { readonly _tag: 'record'; readonly type: string; readonly fields: Readonly<Record<string, AppleEventValue>> }
    | { readonly _tag: 'specifier'; readonly class: string; readonly form: typeof Form.Type; readonly key: AppleEventValue; readonly container?: AppleEventValue };

const member = Schema.suspend((): Schema.Codec<AppleEventValue> => AppleEventValue);
const Arguments = Schema.Record(Schema.String, member);
const record = Schema.StructWithRest(Schema.Struct({ _tag: Schema.optionalKey(Schema.Null) }), [Arguments]);
const AppleEventValue = Object.assign(
    Schema.Union([
        Schema.Null,
        Schema.Boolean,
        Schema.Finite,
        Schema.String,
        Schema.Array(member),
        descriptors,
        Schema.TaggedStruct('record', { type: descriptorType, fields: Arguments }),
        Schema.TaggedStruct('specifier', { class: Schema.String, form: Form, key: member, container: Schema.optionalKey(member) }),
        record,
    ]),
    { Arguments, Timestamp },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppleEventValue };
