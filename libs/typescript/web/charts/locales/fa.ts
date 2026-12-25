import type { en } from '#/locales/en';

// --- [VALUES] --------------------------------------------------------------------------

const fa: typeof en = { missing: 'بدون داده', table: 'جدول داده‌ها', series: 'سری‌ها', reading: ({ title, rows }, format) => `${title}: ${format.list(rows)}` };

// --- [EXPORTS] -------------------------------------------------------------------------

export { fa };
