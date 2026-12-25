import { Array, Equal, MutableRef, Option, Record, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type SpectrumControl = HTMLElement & { disabled: boolean };

declare global {
    interface HTMLElementTagNameMap {
        readonly 'sp-action-button': SpectrumControl & { quiet: boolean };
        readonly 'sp-checkbox': SpectrumControl & { checked: boolean };
        readonly 'sp-detail': HTMLElement;
        readonly 'sp-label': HTMLElement;
        readonly 'sp-menu': HTMLElement;
        readonly 'sp-menu-item': SpectrumControl;
        readonly 'sp-picker': SpectrumControl & { selectedIndex: number };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const element = <K extends keyof HTMLElementTagNameMap>(tag: K, fields: Partial<HTMLElementTagNameMap[K]> = {}, ...children: readonly HTMLElement[]): HTMLElementTagNameMap[K] => {
    const node = document.createElement(tag);
    node.append(...children);
    return Object.assign(node, fields);
};

const Spectrum = {
    element,
    picker: <A>(label: string, options: readonly (readonly [string, A])[]) => {
        const labels = Array.map(options, ([textContent]) => element('sp-menu-item', { textContent }));
        const children = Record.collect({ label: element('sp-label', { textContent: label }), options: element('sp-menu', {}, ...labels) }, (slot, child) => {
            child.setAttribute('slot', slot);
            return child;
        });
        const control = element('sp-picker', { selectedIndex: options.length > 0 ? 0 : -1 }, ...children);
        const stated = MutableRef.make({ index: control.selectedIndex });
        return {
            element: control,
            read: () => Option.map(Array.get(options, control.selectedIndex), ([, value]) => value),
            select: (value: A) => Object.assign(control, { selectedIndex: MutableRef.setAndGet(stated, { index: options.findIndex(([, option]) => Equal.equals(option, value)) }).index }),
            changes: Stream.fromEventListener(control, 'change').pipe(
                Stream.mapAccum(
                    () => ({ stated: MutableRef.get(stated), index: control.selectedIndex }),
                    (seen, event) => {
                        const latest = { stated: MutableRef.get(stated), index: control.selectedIndex };
                        return [latest, latest.index === (latest.stated === seen.stated ? seen.index : latest.stated.index) ? [] : [event]];
                    },
                ),
            ),
        };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Spectrum };
