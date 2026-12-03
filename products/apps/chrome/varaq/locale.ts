// --- [OPERATIONS] ----------------------------------------------------------------------

const localize = (): void => {
    Object.assign(document.documentElement, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') } satisfies Partial<HTMLElement>);
    [document, ...Array.from(document.querySelectorAll('template'), ({ content }) => content)]
        .flatMap((root) => [...root.querySelectorAll<HTMLElement>('[data-message]')])
        .forEach((element) => {
            const text = browser.i18n.getMessage(element.dataset['message'] ?? '');
            Object.assign(element, element instanceof HTMLInputElement ? { placeholder: text } : { textContent: text });
        });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { localize };
