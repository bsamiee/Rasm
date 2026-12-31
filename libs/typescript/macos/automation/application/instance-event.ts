import { Schema, Struct } from 'effect';
import { Instance } from '#/application/instance';
import { InterfaceElement } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

const container = { container: InterfaceElement.Ref, ...Struct.pick(InterfaceElement.cases.container.fields, ['kind', 'title']) };
const control = { control: InterfaceElement.Ref, ...Struct.pick(InterfaceElement.cases.control.fields, ['kind']) };
const Answer = Schema.Struct({ ref: InterfaceElement.Ref, label: Schema.optionalKey(Schema.String) });

class InstanceEvent extends Schema.Opaque<InstanceEvent>()(
    Schema.Struct({
        instance: Instance.fields.instance,
        sequence: Schema.Int,
        at: Schema.DateTimeUtcFromString,
        change: Schema.TaggedUnion({
            started: { identifier: Schema.optionalKey(Instance.fields.identifier), name: Instance.fields.name, url: Schema.optionalKey(Instance.fields.url) },
            opened: { ...container, buttons: Schema.Array(Answer), ...Struct.pick(InterfaceElement.cases.container.fields, ['text']) },
            closed: { ...container, front: Schema.optionalKey(Schema.String) },
            prompting: { ...container, answers: Schema.Array(Answer), secure: Schema.optionalKey(Answer), activation: Schema.optionalKey(Instance.ActivationState), ...Struct.pick(InterfaceElement.cases.container.fields, ['text', 'default', 'cancel', 'close']) },
            consenting: { granted: Schema.optionalKey(Schema.Boolean) },
            focused: control,
            value: { ...control, value: InterfaceElement.AttributeValue },
            selection: { ...control, evidence: InterfaceElement.cases.control.fields.selected.schema },
            hidden: { hidden: Schema.Boolean },
            status: { status: Instance.State.cases.running.fields.status },
            announced: { text: Schema.String, priority: Schema.optionalKey(Schema.Literals(['low', 'medium', 'high'])) },
            reported: { report: Instance.CrashReport },
            sampled: { report: Schema.URL },
            exited: { termination: Instance.State.cases.exited.fields.termination },
        }),
    }),
) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { InstanceEvent };
