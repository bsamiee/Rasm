import { Schema } from 'effect';
import { Timestamp } from '#/timestamp';

// --- [VALUES] --------------------------------------------------------------------------

const roman = new TextDecoder('macintosh').decode(Uint8Array.from({ length: 128 }, (_, index) => index + 128));

// --- [TYPES] ---------------------------------------------------------------------------

const code = (width: number) =>
    Schema.String.check(
        Schema.makeFilter(
            (text) => {
                const characters = Array.from(text);
                return (text.length === 2 + 2 * width && /^0x[\dA-Fa-f]+$/v.test(text)) || (characters.length === width && characters.every((character) => character.charCodeAt(0) < 128 || roman.includes(character)));
            },
            { expected: `${width} MacRoman characters or a ${2 * width}-digit hexadecimal code` },
        ),
    );

const descriptorType = code(4);
const named = { name: Schema.String };
const descriptors = Schema.TaggedUnion({ type: named, enumerator: named, date: { date: Timestamp }, file: { url: Schema.String.check(Schema.isPattern(/^file:/iv)) }, opaque: { type: descriptorType, data: Schema.String.check(Schema.isBase64()), value: Schema.optionalKey(Schema.String) } });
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

const AppleEventValue = Schema.suspend((): Schema.Codec<AppleEventValue> => AppleEventValue).pipe((member) => {
    const Arguments = Schema.Record(Schema.String, member);
    return Object.assign(
        Schema.Union([
            Schema.Null,
            Schema.Boolean,
            Schema.Finite,
            Schema.String,
            Schema.Array(member),
            descriptors,
            Schema.TaggedStruct('record', { type: descriptorType, fields: Arguments }),
            Schema.TaggedStruct('specifier', { class: Schema.String, form: Form, key: member, container: Schema.optionalKey(member) }),
            Schema.StructWithRest(Schema.Struct({ _tag: Schema.optionalKey(Schema.Null) }), [Arguments]),
        ]),
        { Arguments, EventCode: code(8) },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppleEventValue };
