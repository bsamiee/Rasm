const all = (selector, root = document) => [...root.querySelectorAll(selector)];
const [menu, contents, dialog, mode, query, hits] = ['.menu', '#contents', 'dialog', '#mode', '#query', '#hits'].map((selector) => document.querySelector(selector));

const compact = (node) => node.textContent.replaceAll(/\s+/gv, ' ').trim();
const fold = (value) => value.normalize('NFKC').toLowerCase();

const entries = all('main :is(h2, h3, h4, p, tbody tr, pre, li)')
    .filter((node) => !(node.matches('p') && node.closest('li, td')))
    .map((node, index) => {
        node.id ||= `entry-${index}`;
        const label = node.matches('tr') ? [...node.cells].map(compact).join('  ·  ') : compact(node);
        return { label, lead: fold(compact(node.querySelector('td') ?? node)), node, text: fold(label), title: compact((node.closest('section') ?? document).querySelector(':is(h1, h2, h3) a')) };
    });

const owners = new Map(entries.map((entry) => [entry.node, entry]));
const order = (word) => fold(word).replace(/^[^\p{L}\p{N}]+/v, '') || word;
const terms = [
    ...new Map(
        [...all('main :is(td:first-child, :is(h2, h3, h4) a)'), ...all('main :is(p, li, td) :is(code, a)').filter((node) => /^[^\p{L}\p{N}]*\p{L}{2}/v.test(node.textContent))]
            .map((node) => ({ ...owners.get(node.closest('tr, li, p, h2, h3, h4')), word: compact(node) }))
            .toReversed()
            .map((term) => [fold(term.word), term]),
    ).values(),
].toSorted((left, right) => order(left.word).localeCompare(order(right.word), 'en'));

const rank = (entry, text) => [entry.lead === text, entry.lead.startsWith(text), entry.text.includes(text), true].indexOf(true);
const found = (text) => {
    const words = text.split(' ');
    const holds = (value) => words.every((word) => value.includes(word));
    const named = hits.classList.contains('index') ? terms.filter(({ word }) => holds(fold(word))) : [];
    const matches = text === '' ? entries.filter(({ node }) => node.matches('h2')) : entries.filter((entry) => holds(entry.text)).toSorted((left, right) => rank(left, text) - rank(right, text));
    return named.length > 0 ? named : matches;
};

const element = (tag, textContent) => Object.assign(document.createElement(tag), { textContent });
const excerpt = (label, text, word) => {
    const start = Math.max(0, text.indexOf(word) - 39);
    const end = start + 170;
    return `${start > 0 ? '…' : ''}${label.slice(start, end)}${label.length > end ? '…' : ''}`;
};
const hit =
    (text) =>
    ({ label, node, text: body, title, word }) => {
        const link = Object.assign(document.createElement('a'), { href: `#${node.id}` });
        link.append(...(word === undefined ? (node.matches('h2, h3, h4') ? [label] : [element('small', title), excerpt(label, body, text.split(' ')[0])]) : [element('b', word), element('small', title)]));
        link.addEventListener('click', () => {
            dialog.close();
            node.animate({ outline: ['2px solid var(--accent)', '2px solid var(--accent)'], outlineOffset: ['0.28rem', '0.28rem'] }, 2000);
        });
        return link;
    };
const show = () => {
    const text = fold(compact({ textContent: query.value }));
    const links = found(text).map(hit(text));
    hits.replaceChildren(...(links.length > 0 ? links : [element('p', 'No matches')]));
    hits.scrollTop = 0;
};

const expand = (open) => {
    menu.setAttribute('aria-expanded', String(open));
    contents.classList.toggle('open', open);
};
const search = (index) => () => {
    expand(false);
    query.value = hits.classList.contains('index') === index ? query.value : '';
    query.placeholder = index ? 'Filter terms and syntax' : 'Find terms, syntax and code';
    hits.classList.toggle('index', index);
    mode.textContent = index ? 'Index' : 'Search';
    show();
    dialog.open || dialog.showModal();
    query.select();
};

const sections = all('main section');
const links = new Map(all('a', contents).map((link) => [decodeURIComponent(link.hash.slice(1)), link]));
const locate = () => {
    const threshold = document.querySelector('header').offsetHeight + 60;
    const link = links.get((sections.findLast((section) => section.getBoundingClientRect().top <= threshold) ?? sections[0]).id);
    if (!link.hasAttribute('aria-current')) {
        contents.querySelector('[aria-current]')?.removeAttribute('aria-current');
        link.setAttribute('aria-current', 'location');
        const top = link.getBoundingClientRect().top - contents.getBoundingClientRect().top;
        contents.scrollTop += top < 0 || top + link.offsetHeight > contents.clientHeight ? top - contents.clientHeight / 2 : 0;
    }
};

document.querySelector('#find').addEventListener('click', search(false));
document.querySelector('#terms').addEventListener('click', search(true));
document.querySelector('.close').addEventListener('click', () => dialog.close());
menu.addEventListener('click', () => expand(!contents.classList.contains('open')));
contents.addEventListener('click', ({ target }) => target.closest('a') && expand(false));
dialog.addEventListener('click', ({ target }) => target === dialog && dialog.close());
query.addEventListener('input', show);
dialog.addEventListener('keydown', (event) => {
    const rows = [query, ...all('a', hits)];
    const steps = { ArrowDown: 1, ArrowUp: -1 };
    const row = rows[rows.indexOf(event.target) + steps[event.key]];
    if (row !== undefined || (event.key === 'Enter' && event.target === query)) {
        event.preventDefault();
        row === undefined ? rows[1]?.click() : row.focus();
    }
});
document.addEventListener('keydown', (event) => {
    if (((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') || (event.key === '/' && !dialog.open)) {
        event.preventDefault();
        search(false)();
    }
    event.key === 'Escape' && expand(false);
});
document.addEventListener('scroll', locate, { passive: true });
locate();
