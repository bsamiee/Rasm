import { Array, Equal, MutableRef, Record } from 'effect';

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const Spectrum = {
    element,
    picker: <A>(label: string, options: readonly (readonly [string, A])[]) => {
        const values = Array.map(options, ([, value]) => value);
        const selection = MutableRef.make(options.length > 0 ? 0 : -1);
        const items = Array.map(options, ([textContent]) => element('sp-menu-item', { textContent }));
        const children = Record.collect({ label: element('sp-label', { textContent: label }), options: element('sp-menu', {}, ...items) }, (slot, child) => {
            child.setAttribute('slot', slot);
            return child;
        });
        const control = element('sp-picker', { selectedIndex: MutableRef.get(selection) }, ...children);
        return {
            element: control,
            read: () => Array.get(values, control.selectedIndex),
            select: (value: A) => Object.assign(control, { selectedIndex: MutableRef.setAndGet(selection, values.findIndex(Equal.equals(value))) }),
            onChange: (work: () => void) => {
                const listener = () => {
                    if (MutableRef.getAndSet(selection, control.selectedIndex) !== control.selectedIndex) {
                        work();
                    }
                };
                control.addEventListener('change', listener);
                return () => control.removeEventListener('change', listener);
            },
        };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Spectrum };
