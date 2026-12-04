import { Schema, Struct } from 'effect';
import { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import { Element } from '#/element';
import { ApplicationFailure } from '#/failure';

// --- [MODELS] --------------------------------------------------------------------------

const container = { container: Element.Ref, ...Struct.pick(Element.cases.container.fields, ['kind', 'title']) };
const control = { control: Element.Ref, kind: Element.cases.control.fields.kind };
const answer = Schema.Struct({ ref: Element.Ref, label: Schema.optionalKey(Schema.String) });
const Change = Schema.TaggedUnion({
    started: { identifier: Schema.optionalKey(Instance.fields.identifier), name: Instance.fields.name, url: Schema.optionalKey(Instance.fields.url) },
    opened: container,
    closed: { ...container, front: Schema.optionalKey(Schema.String) },
    prompting: { ...container, answers: Schema.Array(answer), secure: Schema.optionalKey(answer), activation: Schema.optionalKey(Instance.ActivationState), ...Struct.pick(Element.cases.container.fields, ['text', 'default', 'cancel', 'close']) },
    consenting: { granted: Schema.optionalKey(Schema.Boolean) },
    focused: control,
    value: { ...control, value: Element.AttributeValue },
    selection: { ...control, evidence: Element.cases.control.fields.selected.schema },
    hidden: { hidden: Schema.Boolean },
    status: { status: Instance.State.Status },
    announced: { text: Schema.String, priority: Schema.optionalKey(Schema.Literals(['low', 'medium', 'high'])) },
    reported: { report: Instance.Report },
    sampled: { report: Schema.URLFromString },
    exited: { termination: Instance.State.Termination },
});
const InstanceEvent = Schema.Struct({ instance: Instance.fields.instance, sequence: Schema.Int, at: Schema.DateTimeUtcFromString, change: Change });
const Event = Object.assign(
    Schema.TaggedUnion({
        installations: Installation.Listing.fields,
        instances: { read: Instance.pipe(Schema.Array, ApplicationFailure.read) },
        changed: { read: ApplicationFailure.read(InstanceEvent) },
        observed: { instance: Instance.fields.instance, identifier: Schema.optionalKey(Schema.String), language: Schema.String, observation: Element.Observation },
        session: { read: ApplicationFailure.read(Schema.Struct({ onConsole: Schema.Boolean, locked: Schema.Boolean, asleep: Schema.Boolean, secureInput: Schema.Boolean })) },
        pressure: {
            read: ApplicationFailure.read(
                Schema.Struct({
                    memory: Schema.Union([Schema.Literals(['normal', 'warning', 'critical']), Schema.TemplateLiteral([Schema.Int])]),
                    thermal: Schema.Union([Schema.Literals(['nominal', 'moderate', 'heavy', 'trapping', 'sleeping']), Schema.TemplateLiteral([Schema.Int])]),
                    advisory: ApplicationFailure.read(Schema.Record(Schema.String, Schema.Union([Schema.Literals(['bad', 'ok', 'great']), Schema.TemplateLiteral([Schema.Int])]))),
                    lowPowerMode: Schema.Boolean,
                }),
            ),
        },
    }),
    { InstanceEvent },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Event };
