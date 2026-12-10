// --- [OPERATIONS] ----------------------------------------------------------------------

const scopes = (root: ParentNode): readonly ParentNode[] => [root, ...Array.from(root.querySelectorAll('template')).flatMap(({ content }) => scopes(content))];

const localize = (root: HTMLElement): void => {
    Object.assign(root, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') });
    scopes(root)
        .flatMap((scope) => [...scope.querySelectorAll<HTMLElement>('[data-message]')])
        .forEach((element) => {
            const text = browser.i18n.getMessage(element.dataset['message'] ?? '');
            Object.assign(element, element instanceof HTMLInputElement ? { placeholder: text } : { textContent: text });
        });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { localize };
