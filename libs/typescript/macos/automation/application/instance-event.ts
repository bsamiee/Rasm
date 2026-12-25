import { Schema, Struct } from 'effect';
import { Instance } from '#/application/instance';
import { Element } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

const container = { container: Element.Ref, ...Struct.pick(Element.cases.container.fields, ['kind', 'title']) };
const control = { control: Element.Ref, ...Struct.pick(Element.cases.control.fields, ['kind']) };
const Answer = Schema.Struct({ ref: Element.Ref, label: Schema.optionalKey(Schema.String) });
class InstanceEvent extends Schema.Opaque<InstanceEvent>()(
    Schema.Struct({
        instance: Instance.fields.instance,
        sequence: Schema.Int,
        at: Schema.DateTimeUtcFromString,
        change: Schema.TaggedUnion({
            started: { identifier: Schema.optionalKey(Instance.fields.identifier), name: Instance.fields.name, url: Schema.optionalKey(Instance.fields.url) },
            opened: { ...container, buttons: Schema.Array(Answer), ...Struct.pick(Element.cases.container.fields, ['text']) },
            closed: { ...container, front: Schema.optionalKey(Schema.String) },
            prompting: { ...container, answers: Schema.Array(Answer), secure: Schema.optionalKey(Answer), activation: Schema.optionalKey(Instance.ActivationState), ...Struct.pick(Element.cases.container.fields, ['text', 'default', 'cancel', 'close']) },
            consenting: { granted: Schema.optionalKey(Schema.Boolean) },
            focused: control,
            value: { ...control, value: Element.AttributeValue },
            selection: { ...control, evidence: Element.cases.control.fields.selected.schema },
            hidden: { hidden: Schema.Boolean },
            status: { status: Instance.State.Status },
            announced: { text: Schema.String, priority: Schema.optionalKey(Schema.Literals(['low', 'medium', 'high'])) },
            reported: { report: Instance.CrashReport },
            sampled: { report: Schema.URL },
            exited: { termination: Instance.State.Termination },
        }),
    }),
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InstanceEvent };
