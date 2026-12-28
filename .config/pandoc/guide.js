const all = (selector, root = document) => [...root.querySelectorAll(selector)];
const [header, menu, contents, dialog, mode, query, hits] = ['header', '.menu', '#contents', 'dialog', '#mode', '#query', '#hits'].map((selector) => document.querySelector(selector));

// --- [INDEX] ---------------------------------------------------------------------------

const HEADINGS = 'h2, h3, h4';
const compact = (value) => value.replaceAll(/\s+/gv, ' ').trim();
const fold = (value) => compact(value).normalize('NFKC').toLowerCase();

const entries = all(`main :is(${HEADINGS}, p, tbody tr, pre, li)`)
    .filter((node) => !(node.matches('p') && node.closest('li, td')))
    .map((node, index) => {
        const cells = node.matches('tr') ? [...node.cells] : [node];
        const label = cells.map((cell) => compact(cell.textContent)).join('  ·  ');
        const heading = (node.closest('section') ?? document).querySelector(':is(h1, h2, h3) a');
        return { label, lead: fold(cells[0].textContent), node: Object.assign(node, { id: node.id || `entry-${index}` }), text: fold(label), title: compact(heading.textContent) };
    });

const { compare } = new Intl.Collator('en');
const owners = new Map(entries.map((entry) => [entry.node, entry]));
const named = [...all(`main :is(td:first-child, :is(${HEADINGS}) a)`), ...all('main :is(p, li, td) :is(code, a)').filter((node) => /^[^\p{L}\p{N}]*\p{L}{2}/v.test(node.textContent))].map((node) => ({ ...owners.get(node.closest(`tr, li, p, ${HEADINGS}`)), word: compact(node.textContent) }));
const terms = [...Map.groupBy(named, ({ word }) => fold(word)).values()].map(([term]) => ({ ...term, order: fold(term.word).replace(/^[^\p{L}\p{N}]+/v, '') || term.word })).toSorted((left, right) => compare(left.order, right.order));

// --- [SEARCH] --------------------------------------------------------------------------

const indexed = () => hits.classList.contains('index');
const rank = ({ lead, text }, sought) => [lead === sought, lead.startsWith(sought), text.includes(sought), true].indexOf(true);
const find = (sought) => {
    const words = sought.split(' ');
    const holds = (value) => words.every((word) => value.includes(word));
    const listed = indexed() ? terms.filter(({ word }) => holds(fold(word))) : [];
    const matches = sought === '' ? entries.filter(({ node }) => node.matches('h2')) : entries.filter(({ text }) => holds(text)).toSorted((left, right) => rank(left, sought) - rank(right, sought));
    return listed.length > 0 ? listed : matches;
};

const element = (tag, textContent) => Object.assign(document.createElement(tag), { textContent });
const excerpt = ({ label, text }, [word]) => {
    const start = Math.max(0, text.indexOf(word) - 39);
    const end = start + 170;
    return `${start > 0 ? '…' : ''}${label.slice(start, end)}${label.length > end ? '…' : ''}`;
};
const link = (sought) => (found) => {
    const { label, node, title, word } = found;
    const passage = node.matches(HEADINGS) ? [label] : [element('small', title), excerpt(found, sought.split(' '))];
    const row = Object.assign(document.createElement('a'), { href: `#${node.id}` });
    row.append(...(word === undefined ? passage : [element('b', word), element('small', title)]));
    row.addEventListener('click', () => {
        const outline = '2px solid var(--accent)';
        dialog.close();
        node.animate({ outline: [outline, outline], outlineOffset: ['0.28rem', '0.28rem'] }, 2000);
    });
    return row;
};
const show = () => {
    const sought = fold(query.value);
    const links = find(sought).map(link(sought));
    hits.replaceChildren(...(links.length > 0 ? links : [element('p', 'No matches')]));
    hits.scrollTop = 0;
};

// --- [CONTENTS] ------------------------------------------------------------------------

const sections = all('main section');
const topics = new Map(all('a', contents).map((topic) => [decodeURIComponent(topic.hash.slice(1)), topic]));
const locate = () => {
    const reached = sections.findLast((section) => section.getBoundingClientRect().top <= header.offsetHeight + 60) ?? sections[0];
    const topic = topics.get(reached.id);
    const current = contents.querySelector('[aria-current]');
    if (topic !== current) {
        current?.removeAttribute('aria-current');
        topic.setAttribute('aria-current', 'location');
        const top = topic.getBoundingClientRect().top - contents.getBoundingClientRect().top;
        contents.scrollTop += top < 0 || top + topic.offsetHeight > contents.clientHeight ? top - contents.clientHeight / 2 : 0;
    }
};
const expand = (open) => {
    menu.setAttribute('aria-expanded', String(open));
    contents.classList.toggle('open', open);
};

// --- [CONTROLS] ------------------------------------------------------------------------

const open = (index) => () => {
    expand(false);
    query.value = indexed() === index ? query.value : '';
    query.placeholder = index ? 'Filter terms and syntax' : 'Find terms, syntax and code';
    hits.classList.toggle('index', index);
    mode.textContent = index ? 'Index' : 'Search';
    show();
    dialog.showModal();
    query.select();
};
const claim = (run) => (event) => {
    event.preventDefault();
    run();
};
const step = ({ key, target }) => {
    const rows = [query, ...all('a', hits)];
    const row = rows[rows.indexOf(target) + { ArrowDown: 1, ArrowUp: -1 }[key]];
    const first = key === 'Enter' && target === query ? rows[1] : undefined;
    return (row && claim(() => row.focus())) ?? (first && claim(() => first.click()));
};
const shortcut = ({ ctrlKey, key, metaKey }) => (((metaKey || ctrlKey) && key.toLowerCase() === 'k') || (key === '/' && !dialog.open) ? claim(open(false)) : undefined);
const press = (action) => (event) => {
    action(event)?.(event);
};

document.querySelector('#find').addEventListener('click', open(false));
document.querySelector('#terms').addEventListener('click', open(true));
menu.addEventListener('click', () => {
    expand(!contents.classList.contains('open'));
});
contents.addEventListener('click', ({ target }) => {
    expand(contents.classList.contains('open') && target.closest('a') === null);
});
dialog.addEventListener('click', ({ target }) => {
    if (target === dialog || target.matches('.close')) {
        dialog.close();
    }
});
dialog.addEventListener('keydown', press(step));
query.addEventListener('input', show);
document.addEventListener('keydown', press(shortcut));
document.addEventListener('scroll', locate, { passive: true });
locate();
