// --- [VALUES] --------------------------------------------------------------------------

const PASSAGES = {
    latin: '“The architectural archive records detailed specifications for clerestory glazing, thermal bridges, and daylight studies. Office fit-outs require flexible furniture layouts and precise typographic hierarchy. AVATAR lettering and efficient floor plans illustrate the brief.” ',
    persian: 'مَعماریِ شَهری، نَظمِ فَضا و تَناسُبِ نور را در بَناهایِ فَرهَنگی بَررَسی می‌کند۔ خَطِ فارسی با حُروفِ پِیوَسته و کَشیده در طراحیِ نَشریاتِ تاریخی نَقشِ مُهِمّی دارد۔ ',
    mixed: 'Project Rasm 2026: مَعماریِ شَهری و تَناسُبِ نور، فَصلِ ۱۲۳۴. The revised drawings show the east elevation. نَشریاتِ فَرهَنگی، خَطِ فارسی و طراحیِ نُسخه‌ها. V2: office floor plan. ',
    turkish: 'İstanbul ışıltılı bir mimarlık arşivini barındırıyor. istanbul ve İzmir. ',
    heading: 'AVATAR WAVE TYPOGRAPHY ARCHITECTURAL DRAFTING OFFICE FLOOR PLAN AND EDITORIAL SPACING ',
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const passage = (name: keyof typeof PASSAGES, length: number) => PASSAGES[name].repeat(Math.ceil(length / PASSAGES[name].length)).slice(0, length);

// --- [EXPORTS] -------------------------------------------------------------------------

export { passage };
