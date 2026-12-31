import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import type { Capture } from '@rasm/macos-automation/capture';
import type { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { Array, Match, Predicate, Record, Struct } from 'effect';
import type { Tool } from 'effect/ai';
import type { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Element = NonNullable<Tool.Success<(typeof AutomationTools)['tools']['view']>['elements']>[number];
type Value = typeof InterfaceElement.AttributeValue.Type;

// --- [OPERATIONS] ----------------------------------------------------------------------

const attributes = (fields: Record.ReadonlyRecord<string, Value>): readonly number[] => Record.values(fields).flatMap(value);
const value: (input: Value) => readonly number[] = Match.type<Value>().pipe(
    Match.tag('element', ({ id }) => [id]),
    Match.tag('list', ({ values }): readonly number[] => values.flatMap(value)),
    Match.tag('record', ({ fields }) => attributes(fields)),
    Match.tag('attributedText', ({ value: text }) => text.runs.flatMap((run) => attributes(run.attributes))),
    Match.orElse(Array.empty<number>),
);

const related = Match.typeTags<Element>()({ container: (node) => [node.default, node.cancel, node.close, ...(node.windowButtons ?? [])], control: (node) => [node.opens, node.alternate, node.disclosedBy], option: Array.empty<number> });
const element = (node: Element): readonly number[] => [
    node.ref,
    ...Array.filter(related(node), Predicate.isNotUndefined),
    ...(node._tag === 'option' ? [] : (node.runs ?? []).flatMap((run) => attributes(run.attributes))),
    ...(node._tag === 'control' && node.value !== undefined ? value(node.value) : []),
    ...node.children.flatMap(element),
];

const change = Match.type<InstanceEvent['change']>().pipe(
    Match.tag('opened', ({ container, buttons }) => [container, ...buttons.map(Struct.get('ref'))]),
    Match.tag('closed', ({ container }) => [container]),
    Match.tag('prompting', (prompt) => [prompt.container, ...prompt.answers.map(Struct.get('ref')), ...[prompt.secure?.ref, prompt.default, prompt.cancel, prompt.close].flatMap(Array.fromNullishOr)]),
    Match.tag('selection', 'focused', ({ control }) => [control]),
    Match.tag('value', (event) => [event.control, ...value(event.value)]),
    Match.orElse(Array.empty<number>),
);

const references = {
    element,
    change,
    image: ({ generatedNames, markers = [] }: Pick<typeof Capture.Image.Type, 'generatedNames' | 'markers'>) => [...Array.getSuccesses(Array.fromNullishOr(generatedNames)).flat().map(Struct.get('ref')), ...markers.flatMap((marker) => (marker._tag === 'event' ? change(marker.change) : []))],
    windows: (state: Instance['state']) => Array.flatMapNullishOr(Instance.windows(state), Struct.get('container')),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { references };
