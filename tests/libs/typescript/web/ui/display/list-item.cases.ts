import { ListItem } from '@rasm/web-ui/display/list-item';
import { DisplayShortcut } from '@rasm/web-ui/display/shortcut';
import { Part } from '@rasm/web-ui/part';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button, Menu } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const people = [{ label: 'Eli Wren', description: 'Last seen five months ago in a place with a long name' }, { label: 'علی رضایی', description: 'Never signed in' }, { label: 'Noor Haddad' }] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Invited: { person: Schema.String }, Picked: { action: Schema.String }, Toggled: { open: Schema.Boolean } });

// --- [FIXTURES] ------------------------------------------------------------------------

const ActionMenu = Part(Menu);

const Rows = Html.component({ name: 'Rows', props: Schema.Struct({ dir: Schema.Literals(['ltr', 'rtl']) }), model: Schema.Struct({ announcement: Schema.String, open: Schema.Boolean }), message: Message }).make({
    init: () => ({ announcement: '', open: false }),
    update: { Invited: ($, { person }) => $.evolve({ announcement: `Invited ${person}` }), Picked: ($, { action }) => $.evolve({ announcement: `Picked ${action}` }), Toggled: ($, { open }) => $.evolve({ open }) },
    view: (h, { announcement, open }) =>
        h.div.attr('dir', h.props.dir).children(
            h.ul
                .style({ inlineSize: '380px', padding: '0' })
                .children(
                    people.map((person) =>
                        ListItem(
                            h,
                            { ...person, leading: h.span.attr('aria-hidden', 'true').children('●'), trailing: Button(h, { element: Part(h.button, 'button', { size: 's' }), onPress: Message.Invited({ person: person.label }) }).children('Invite') },
                            Part(h.li, 'item').key(person.label),
                            h.a.attr('href', `#${encodeURIComponent(person.label)}`),
                        ),
                    ),
                ),
            ListItem(h, { label: 'Storage', description: '12 of 50 GB used', trailing: 'Pro' }),
            Button(h, { element: ListItem(h, { label: 'Publish', disabled: 'Nothing changed since Monday' }, Part(h.button, 'button')), props: { disabled: true, focusableWhenDisabled: true } }),
            ActionMenu(h, {
                props: {
                    open,
                    items: [
                        { value: 'copy', label: 'Copy address' },
                        { value: 'remove', label: 'Remove', disabled: true },
                    ],
                },
                onEmit: { RequestedOpen: () => Message.Toggled({ open: true }), RequestedClose: () => Message.Toggled({ open: false }), Picked: ({ value }) => Message.Picked({ action: value }), Highlighted: () => undefined, RequestedQuery: () => undefined, Settled: () => undefined },
                view: (menu) =>
                    h.div.children(
                        menu.trigger({ element: Part(h.button, 'button') }).children('Actions'),
                        menu.mounted
                            ? menu
                                  .positioner(h.div)
                                  .children(
                                      menu
                                          .popup(h.div)
                                          .children(
                                              ListItem(h, { label: 'Copy address', trailing: DisplayShortcut(h, { keys: 'Mod+C' }).attr('aria-hidden', 'true') }, menu.item({ element: h.div.key('copy'), value: 'copy' })),
                                              ListItem(h, { label: 'Remove', description: 'For everyone on the team', disabled: 'Two people still use it' }, menu.item({ element: h.div.key('remove'), value: 'remove' })),
                                          ),
                                  )
                            : undefined,
                    ),
            }),
            h.output.attr('aria-label', 'Announcement').children(announcement),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ListItemCases = Case.make(Rows, { ltr: { props: { dir: 'ltr' } }, rtl: { props: { dir: 'rtl' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ListItemCases };
