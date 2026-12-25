import { translate } from '@rasm/intl/translate';
import { Array, Equal, Predicate, Schema, Struct } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { decorate } from '#/decorate';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const Root = Html.ref('InputErrorSummary', 'div');

// --- [TYPES] ---------------------------------------------------------------------------

const Path = Schema.Array(Schema.PropertyKey);

const Issues = Schema.Array(Schema.Struct({ ...Schema.StandardSchemaV1FailureResult.fields.issues.value.fields, label: Schema.optional(Schema.String) }));

const Message = UiSchema.TaggedEnum({ Shown: {}, Selected: { path: Path } });

const Events = UiSchema.TaggedEnum({ Selected: { path: Path } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate(
    'en',
    { problem: 'There is a problem', issue: ({ path, message }: { readonly path: string; readonly message: string }) => `${path} · ${message}`, pathSeparator: ' › ' },
    { ar: { problem: 'توجد مشكلة', issue: ({ path, message }) => `${path}: ${message}`, pathSeparator: ' › ' }, fa: { problem: 'مشکلی پیش آمده است', issue: ({ path, message }) => `${path}: ${message}`, pathSeparator: ' › ' } },
);

const normalizeIssues = (issues: typeof Issues.Type) => Array.dedupe(issues.map(({ path = [], ...issue }) => ({ ...issue, path: path.map((segment) => (Predicate.hasProperty(segment, 'key') ? segment.key : segment)) })));

const InputErrorSummary = Object.assign(
    Html.component({ name: 'InputErrorSummary', props: Schema.Struct({ issues: Issues, heading: Schema.optional(Schema.String), autofocus: Schema.optional(Schema.Boolean) }), model: Schema.Null, message: Message, events: Events, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
        init: ($) => ($.props.issues.length === 0 || $.props.autofocus === false ? null : $.set(null).run(HtmlCommand.focus(Root, () => Component.noop))),
        update: { Shown: ($) => $.run(HtmlCommand.focus(Root, () => Component.noop)), Selected: ($, { path }) => $.emit(Events.Selected({ path })) },
        onPropsChange: ({ issues, autofocus = true }, previous) => (autofocus && issues.length > 0 && !Equal.equals(issues, previous.issues) ? Message.Shown() : undefined),
        view: (h) => {
            const messages = texts(h.reads.locale);
            const issues = normalizeIssues(h.props.issues);
            return decorate(h.div, 'card', { tone: 'danger', variant: 'soft' })
                .ref(Root)
                .attrs({ role: 'alert', tabindex: '-1', hidden: issues.length === 0 ? '' : undefined })
                .children(
                    Array.match(issues, {
                        onEmpty: () => undefined,
                        onNonEmpty: (shown) => [
                            h.h2(h.props.heading ?? messages.problem),
                            decorate(h.ul, 'stack', { gap: '2xs' }).children(
                                shown.map(({ path, message, label = path.map(globalThis.String).join(messages.pathSeparator) }, index) =>
                                    h.li.key(`${path.map(globalThis.String).join('.')}:${index}`).children(decorate(h.button.attr('type', 'button').on('click', Message.Selected({ path })), 'button', { variant: 'ghost', tone: 'danger' }).children(label === '' ? message : messages.issue({ path: label, message }))),
                                ),
                            ),
                        ],
                    }),
                );
        },
    }),
    {
        at: (issues: typeof Issues.Type, path: readonly PropertyKey[]): readonly string[] =>
            normalizeIssues(issues)
                .filter((issue) => Equal.equals(issue.path, path))
                .map(Struct.get('message')),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputErrorSummary };
