import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Option, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { type Containment, resolve } from '#/containment.es5';
import { format, parse } from '#/specifier.es5';

// --- [MODELS] --------------------------------------------------------------------------

const Selector = Schema.TaggedUnion({
    Index: { index: Schema.Int },
    Key: { key: Schema.String, value: Schema.Union([Schema.Int, Schema.String]) },
}).annotate({ description: 'Specifier step selector by index, or by key such as id, uuid, fullName, or name' });
const Step = Schema.Struct({ separator: Schema.Literals(['/', '//']), kind: Schema.String, selector: Schema.optionalKey(Selector) });
const Steps = Schema.Array(Step);

class Specifier extends Schema.Class<Specifier, { readonly brand: unique symbol }>('Specifier')({ steps: Steps, end: Schema.optionalKey(Schema.NonEmptyArray(Step).annotate({ description: 'Range end' })) }) {
    static readonly FromString: Schema.Codec<Specifier, string> = Schema.String.annotate({ description: 'Object specifier, / for the application' }).pipe(
        Schema.decodeTo(Specifier, {
            decode: SchemaGetter.transformEffect((text: string, options) => Effect.fromNullishOr(parse(text)).pipe(Effect.mapError(() => new SchemaIssue.InvalidValue({ message: `No object specifier ${text}` }, text, options)))),
            encode: SchemaGetter.transform(format),
        }),
    );
    static readonly locate = (held: Containment, specifier: Pick<Specifier, 'steps' | 'end'>): Effect.Effect<unknown, Unmatched> => {
        const found = resolve(held, specifier);
        return Option.match(Schema.decodeUnknownOption(Unmatched.stated)(found), { onNone: () => Effect.succeed(found), onSome: Effect.fail });
    };

    get path(): string {
        return format(this);
    }
    get root(): boolean {
        return Array.isReadonlyArrayEmpty(this.steps);
    }

    get selector() {
        return Option.flatMapNullishOr(Array.last(this.steps), Struct.get('selector'));
    }
    get parent(): string {
        return format({ steps: Array.dropRight(this.steps, 1) });
    }
    get withoutSelector(): string {
        return format({ steps: Array.map(this.steps, (step, index) => (index === this.steps.length - 1 ? Struct.omit(step, ['selector']) : step)) });
    }
    get isProperty(): boolean {
        return Option.exists(Array.last(this.steps), ({ kind }) => kind.startsWith('@'));
    }
    get name(): Option.Option<string> {
        return Option.flatMap(this.selector, (chosen) => (chosen._tag === 'Key' && chosen.key === 'name' ? Option.some(`${chosen.value}`) : Option.none()));
    }
    get leaf(): string {
        return Array.map([this.steps, ...Array.fromNullishOr(this.end)], (steps) => Option.match(Array.last(steps), { onNone: () => '/', onSome: (step) => format({ steps: [step] }).slice(step.separator.length) })).join(' to ');
    }
}
class Reference extends Schema.Class<Reference, { readonly brand: unique symbol }>('Reference')({ type: Schema.String, specifier: Schema.String, name: Schema.OptionFromOptionalKey(Schema.String), valid: Schema.Boolean }) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reference, Selector, Specifier };
