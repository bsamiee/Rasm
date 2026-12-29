// --- [VALUES] --------------------------------------------------------------------------

const MESSAGE = /^data-message(?:-(?<attribute>.+))?$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const elements = (root: ParentNode): readonly Element[] => [...root.querySelectorAll('*')].flatMap((element) => [element, ...(element instanceof HTMLTemplateElement ? elements(element.content) : [])]);

const localize = (root: HTMLElement): void => {
    Object.assign(root, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') });
    elements(root).forEach((element) => {
        element
            .getAttributeNames()
            .flatMap((name) => {
                const match = MESSAGE.exec(name);
                return match === null ? [] : [{ attribute: match.groups?.['attribute'], text: browser.i18n.getMessage(element.getAttribute(name) ?? '') }];
            })
            .forEach(({ attribute, text }) => (attribute === undefined ? element.replaceChildren(text) : element.setAttribute(attribute, text)));
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { localize };
