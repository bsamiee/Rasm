import type { Action } from '@rasm/macos-automation/action';
import type { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Array, Effect, Match, Predicate, Schema, Stream, Struct } from 'effect';
import { Photoshop } from '#/application';
import { PhotoshopTool } from '#/tool';

// --- [OPERATIONS] ----------------------------------------------------------------------

const controlValue = Match.type<boolean | number | string>().pipe(
    Match.withReturnType<NonNullable<InterfaceDescription['containers'][number]['controls'][number]['value']>>(),
    Match.when(Match.boolean, (value) => ({ _tag: 'bool', value })),
    Match.when(Match.number, (value) => ({ _tag: 'real', value })),
    Match.orElse((value) => ({ _tag: 'text', value })),
);

const isStrokeModifier = Schema.is(Schema.Literals(['option', 'shift']));

// --- [COMPOSITION] ---------------------------------------------------------------------

const PhotoshopInterface = InterfaceSource.toolbar({
    activeTool: Effect.map(Photoshop.activeTool, Struct.pick(['id', 'label'])),
    selectTool: Photoshop.selectTool,
    changes: Stream.unwrap(Photoshop.useSync(Struct.get('notifications'))),
    pointer: Effect.map(Photoshop.use(Struct.get('modalOperations')), (operations) => ({ operations })),
    options: {
        describe: (parent: typeof InterfaceDescription.LocatorPath.Type) =>
            Effect.flatMap(PhotoshopTool.active, (tool) => tool.options()).pipe(
                Effect.map(
                    Array.map(({ path, kind, value }): InterfaceDescription['containers'][number]['controls'][number] => ({
                        locator: [...parent, ...Array.map(path, (key) => ['option', key] as const)],
                        kind,
                        label: { text: Array.lastNonEmpty(path) },
                        value: controlValue(value),
                        ...(kind === 'choice' && { selected: 'attribute' as const }),
                    })),
                ),
            ),
        operate: (tool: string, path: Array.NonEmptyReadonlyArray<string>, to: unknown) =>
            Predicate.isString(to) || Predicate.isNumber(to) || Predicate.isBoolean(to) ? Effect.flatMap(PhotoshopTool.active, (active) => new PhotoshopTool({ ...active, id: tool }).set(path, to)) : ObjectModelError.invalid(`option ${path.join(' ')} of tool ${tool} takes a boolean, number or text`)(),
    },
    canvas: {
        view: Photoshop.viewport,
        apply: Effect.fnUntraced(function* ({ pointer, path = [], stylus, modifiers, hold, every, jitter }: typeof Action.PointerInput.Type) {
            const samples = Array.prepend(path, pointer);
            const tool = yield* PhotoshopTool.active;
            const { member, approximated } = yield* tool.draw({ points: Array.map(samples, ({ at, pressure = 1 }) => [...at, pressure] as const), modifiers: modifiers.filter(isStrokeModifier) });
            const metrics = samples.flatMap((sample) => Struct.keys(Struct.omit(sample, ['at', 'pressure'])));
            const unsupported = { stylus: stylus !== undefined, timing: [hold, every, jitter].some(Predicate.isNotUndefined), modifiers: !modifiers.every(isStrokeModifier) };
            return { member, approximated: Array.dedupe([...approximated, ...metrics, ...Struct.keys(unsupported).filter((name) => unsupported[name])]) };
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PhotoshopInterface };
