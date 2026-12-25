import type { en } from '#/locales/en';

// --- [VALUES] --------------------------------------------------------------------------

const ar: typeof en = { missing: 'لا توجد بيانات', table: 'جدول البيانات', series: 'السلاسل', reading: ({ title, rows }, format) => `${title}: ${format.list(rows)}` };

// --- [EXPORTS] -------------------------------------------------------------------------

export { ar };
