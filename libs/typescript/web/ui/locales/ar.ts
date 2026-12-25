import type { en } from '#/locales/en';

// --- [VALUES] --------------------------------------------------------------------------

const ar: typeof en = {
    problem: 'توجد مشكلة',
    pathSeparator: ' › ',
    close: 'إغلاق',
    skip: 'تخطَّ إلى المحتوى',
    sections: 'في هذه الصفحة',
    carousel: 'عرض شرائح',
    slide: 'شريحة',
    previous: 'الشريحة السابقة',
    next: 'الشريحة التالية',
    moveUp: 'نقل لأعلى',
    moveDown: 'نقل لأسفل',
    moveLeft: 'نقل لليسار',
    moveRight: 'نقل لليمين',
    moveTo: 'نقل إلى الموضع',
    actions: 'إجراءات',
    previousItems: 'العناصر السابقة',
    nextItems: 'العناصر التالية',
    zoom: 'التكبير',
    zoomIn: 'تكبير',
    zoomOut: 'تصغير',
    zoomReset: 'إعادة ضبط التكبير',
    search: 'بحث',
    searchPlaceholder: 'اكتب للبحث',
    filter: 'تصفية',
    clearSearch: 'مسح البحث',
    noResults: 'لا توجد نتائج',
    issue: ({ path, message }) => `${path}: ${message}`,
    select: ({ label }) => `تحديد ${label}`,
    reorder: ({ label }) => `إعادة ترتيب ${label}`,
    position: ({ position, count }, format) => `${format.number(position)} من ${format.number(count)}`,
    selected: (count, format) => format.plural(count, { zero: 'لم يُحدَّد أي عنصر', one: 'عنصر واحد محدد', two: 'عنصران محددان', few: `${format.number(count)} عناصر محددة`, many: `${format.number(count)} عنصرًا محددًا`, other: `${format.number(count)} عنصر محدد` }),
    results: (count, format) => format.plural(count, { zero: 'لا توجد نتائج', one: 'نتيجة واحدة', two: 'نتيجتان', few: `${format.number(count)} نتائج`, many: `${format.number(count)} نتيجة`, other: `${format.number(count)} نتيجة` }),
    PickedUp: ({ labels, position, count }, format) => `تم التقاط ${format.list(labels)}، الموضع ${format.number(position)} من ${format.number(count)}. استخدم مفاتيح الأسهم للنقل، واضغط مرة أخرى للإفلات، أو Escape للإلغاء.`,
    Moved: ({ labels, position, count }, format) => `نُقل ${format.list(labels)} إلى الموضع ${format.number(position)} من ${format.number(count)}.`,
    Dropped: ({ labels, position, count }, format) => `أُفلت ${format.list(labels)} في الموضع ${format.number(position)} من ${format.number(count)}.`,
    Cancelled: ({ labels, position, count }, format) => `أُلغي نقل ${format.list(labels)}، الموضع ${format.number(position)} من ${format.number(count)}.`,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ar };
