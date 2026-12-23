import { Schema, Struct } from 'effect';
import { Installation } from '#/application/installation';
import { CrashReport, Instance } from '#/application/instance';
import { AutomationError } from '#/errors';
import { AttributeValue, Element, ElementObservation } from '#/interface/element';
import { omitDefault } from '#/omit-default';

// --- [TYPES] ---------------------------------------------------------------------------

const container = { container: Element.Ref, ...Struct.pick(Element.cases.container.fields, ['kind', 'title']) };
const control = { control: Element.Ref, kind: Element.cases.control.fields.kind };
const Answer = Schema.Struct({ ref: Element.Ref, label: Schema.optionalKey(Schema.String) });
const Change = Schema.TaggedUnion({
    started: { identifier: Schema.optionalKey(Instance.fields.identifier), name: Instance.fields.name, url: Schema.optionalKey(Instance.fields.url) },
    opened: { ...container, buttons: Schema.Array(Answer), ...Struct.pick(Element.cases.container.fields, ['text']) },
    closed: { ...container, front: Schema.optionalKey(Schema.String) },
    prompting: { ...container, answers: Schema.Array(Answer), secure: Schema.optionalKey(Answer), activation: Schema.optionalKey(Instance.ActivationState), ...Struct.pick(Element.cases.container.fields, ['text', 'default', 'cancel', 'close']) },
    consenting: { granted: Schema.optionalKey(Schema.Boolean) },
    focused: control,
    value: { ...control, value: AttributeValue },
    selection: { ...control, evidence: Element.cases.control.fields.selected.schema },
    hidden: { hidden: Schema.Boolean },
    status: { status: Instance.State.Status },
    announced: { text: Schema.String, priority: Schema.optionalKey(Schema.Literals(['low', 'medium', 'high'])) },
    reported: { report: CrashReport },
    sampled: { report: Schema.URL },
    exited: { termination: Instance.State.Termination },
});
class InstanceEvent extends Schema.Opaque<InstanceEvent>()(Schema.Struct({ instance: Instance.fields.instance, sequence: Schema.Int, at: Schema.DateTimeUtcFromString, change: Change })) {}
const Session = Schema.Struct({ onConsole: omitDefault(Schema.Boolean, true), ...Struct.Record(['locked', 'asleep', 'secureInput'], omitDefault(Schema.Boolean, false)) });
const Event = Object.assign(
    Schema.TaggedUnion({
        installations: Installation.Listing.fields,
        instances: { read: Instance.pipe(Schema.Array, AutomationError.Result) },
        changed: { read: AutomationError.Result(InstanceEvent) },
        observed: { instance: Instance.fields.instance, identifier: Schema.optionalKey(Schema.String), language: Schema.String, observation: ElementObservation },
        session: { read: AutomationError.Result(Session) },
    }),
    { Session },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Event, InstanceEvent };
