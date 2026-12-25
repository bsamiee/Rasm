import { ActionButton } from '@rasm/web-ui/actions/button';
import { ActionMenu } from '@rasm/web-ui/actions/menu';
import { RadialMenu } from '@rasm/web-ui/actions/radial-menu';
import { ActionToolbar } from '@rasm/web-ui/actions/toolbar';
import { Announcer } from '@rasm/web-ui/announcer';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Duration, Effect, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Ran: { action: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const did = (action: string) => Message.Ran({ action });

const act = (label: string) => ({ label, message: did(label) });

const rows = {
    label: 'Drawing',
    actions: [
        { ...act('Copy'), shortcut: 'Mod+C' },
        { ...act('Send'), disabled: 'Only its owner sends it' },
        { ...act('Left'), group: { label: 'Align', choice: 'one' }, checked: true },
        { ...act('Right'), group: { label: 'Align', choice: 'one' }, checked: false },
        { ...act('Grid'), group: 'Show', checked: true },
        { label: 'Share', actions: [act('Mail'), act('Chat')] },
        { label: 'Export', effect: Effect.as(Effect.sleep('200 millis'), 'Exported'), id: 'export' },
        { label: 'Help', href: '#help' },
        { ...act('Delete'), tone: 'danger', hold: { for: Duration.seconds(1), instead: did('asked') } },
    ],
} as const satisfies ActionMenu<typeof Message.Type>;

const Menus = Html.component({ name: 'Menus', props: Schema.Struct({ language: Schema.optionalKey(Schema.String) }), model: Schema.Struct({ done: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ done: [] }),
    update: { Ran: ($, { action }) => $.evolve({ done: (current) => [...current, action] }) },
    view: (h, { done }) =>
        LocaleProvider(h, {
            props: { locale: new Intl.Locale(h.props.language ?? 'en') },
            view: (region) =>
                h.main.attrs(region).children(
                    Announcer(h, {}),
                    ActionMenu(h, rows),
                    ActionMenu(h, { label: 'Find', filter: 'Find an action', actions: [act('Open'), act('Print')] }),
                    ActionMenu(h, { label: 'Save', message: did('Save'), actions: [act('Save a copy')] }),
                    ActionMenu(h, { label: 'Nothing', actions: [{ ...act('Never'), disabled: true }] }),
                    ActionMenu(h, { label: 'Archive', actions: [{ ...act('Close the year'), disabled: 'Two invoices are open' }] }),
                    ActionMenu(h, {
                        label: 'Window',
                        menus: [
                            { label: 'File', actions: [act('New')] },
                            { label: 'View', actions: [act('Zoom')] },
                        ],
                    }),
                    ActionToolbar(h, {
                        label: 'Text',
                        actions: [{ ...act('Bold'), group: 'Marks', checked: done.includes('Bold') }, { ...act('Italic'), group: 'Marks' }, { label: 'Source', href: '#source' }, (button) => ActionButton(h, { ...act('Drawn'), element: button }), { label: 'More', actions: [act('Clear')] }],
                        trailing: (field) => field.attr('aria-label', 'Size'),
                    }),
                    ActionMenu(h, { label: 'Canvas', openOn: 'context-menu', contextMenuArea: h.div.style({ blockSize: '80px' }).children('Canvas'), actions: [act('Paste')] }),
                    RadialMenu(h, { label: 'Ring', openOn: 'context-menu', contextMenuArea: h.div.style({ blockSize: '320px' }).children('Ring'), actions: [act('North'), act('East'), null, act('West')] }),
                    h.output.attr('aria-label', 'Done').children(done.join(' ')),
                ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const MenuCases = Case.make(Menus, { english: { layer: AtomRegistry.layer }, persian: { props: { language: 'fa' }, layer: AtomRegistry.layer } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { MenuCases };
