import { InterfaceSnapshot } from '@rasm/macos-automation/interface/snapshot';
import { DateTime, Formatter, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const BUILDS = ['22.1.0.19', '22.2.0.4'] as const;
const BUNDLE = 'example.synthetic.layout';
const DIALOG = '["AXDialog","New Document"]';
const DOCUMENT = '[{"key":{"document":{"type":"example.synthetic.document"}},"role":"AXWindow"}]';
const LAYOUT = '["AXWindow","Layout"]';
const OWNER = { username: 'alice', fullName: 'Alice Doe', homedir: '/Users/alice' } as const;
const START = Temporal.Instant.from('2026-11-25T09:00:00Z').epochMilliseconds;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeObservation = Schema.decodeSync(InterfaceSnapshot);
const instant = (minute: number) => DateTime.formatIso(DateTime.makeUnsafe(START + minute * 60_000));
const locate = <const Control extends { readonly role: string; readonly label: { readonly text: string } }>(control: Control) => [Formatter.formatJson([control.role, control.label.text]), control] as const;

const observation = ({ at = 0, opened = at, ...patch }: Omit<Partial<typeof InterfaceSnapshot.Encoded>, 'opened' | 'at'> & { readonly at?: number; readonly opened?: number } = {}) =>
    decodeObservation({ container: DOCUMENT, kind: 'window', build: BUILDS[0], opened: instant(opened), at: instant(at), documents: [], conditions: [], controls: {}, layout: {}, values: {}, ...patch });

// --- [FIXTURES] ------------------------------------------------------------------------

const [BUTTON, BUTTON_SHAPE] = locate({ kind: 'action', role: 'AXButton', label: { text: 'Apply' }, positional: false });
const [RECENT, RECENT_ITEM] = locate({ kind: 'item', role: 'AXMenuItem', label: { text: 'Recent' } });
const [NEW, NEW_ITEM] = locate({ ...RECENT_ITEM, label: { text: 'New Document…' } });
const [UNITS, UNIT_CHOICE] = locate({ kind: 'choice', role: 'AXPopUpButton', label: { text: 'Units' } });
const [WIDTH, WIDTH_CONTROL] = locate({ kind: 'measure', role: 'AXButton', label: { text: 'Width' }, help: 'Page width', positional: true, parent: DIALOG });

const newDocument = [
    observation({ container: LAYOUT, kind: 'window', layer: 0, size: [1440, 900], conditions: [{ _tag: 'documents', held: false }, { _tag: 'modal' }], controls: { [NEW]: { ...NEW_ITEM, shortcut: { key: 'n', modifiers: ['command'] } } } }),
    observation({
        container: DIALOG,
        kind: 'dialog',
        title: 'New Document',
        modal: true,
        layer: 8,
        size: [720, 480],
        at: 1,
        opener: { container: LAYOUT, control: NEW },
        conditions: [
            { _tag: 'value', at: UNITS, value: 'Millimeters' },
            { _tag: 'documents', held: false },
            { _tag: 'modal', at: DIALOG },
        ],
        controls: { [UNITS]: { ...UNIT_CHOICE, options: ['Inches', 'Millimeters', 'Points'] }, [WIDTH]: WIDTH_CONTROL },
        layout: {
            [WIDTH]: [
                [24, 96],
                [120, 22],
            ],
        },
        values: { [UNITS]: 'Millimeters', [WIDTH]: '210 mm' },
    }),
] as const;

const SampleApplication = { BUILDS, BUNDLE, BUTTON, BUTTON_SHAPE, DIALOG, DOCUMENT, LAYOUT, NEW, NEW_ITEM, OWNER, RECENT, RECENT_ITEM, START, UNITS, UNIT_CHOICE, WIDTH, instant, locate, newDocument, observation };

// --- [EXPORTS] -------------------------------------------------------------------------

export { SampleApplication };
