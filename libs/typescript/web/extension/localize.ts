// --- [VALUES] --------------------------------------------------------------------------

const MESSAGE = /^data-message(?:-(?<attribute>.+))?$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const elements = (root: ParentNode): readonly Element[] => [...root.querySelectorAll('*')].flatMap((element) => [element, ...(element instanceof HTMLTemplateElement ? elements(element.content) : [])]);

const localize = (root: HTMLElement): void => {
    Object.assign(root, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') });
    elements(root).forEach((element) => {
        element
            .getAttributeNames()
            .filter((name) => MESSAGE.test(name))
            .map((name) => [name.replace(MESSAGE, '$<attribute>'), browser.i18n.getMessage(element.getAttribute(name) ?? '')] as const)
            .forEach(([attribute, text]) => (attribute === '' ? element.replaceChildren(text) : element.setAttribute(attribute, text)));
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { localize };
