import type { en } from '#/locales/en';

// --- [VALUES] --------------------------------------------------------------------------

const fa: typeof en = {
    problem: 'مشکلی پیش آمده است',
    pathSeparator: ' › ',
    close: 'بستن',
    skip: 'رفتن به محتوا',
    sections: 'در این صفحه',
    carousel: 'نمایش اسلاید',
    slide: 'اسلاید',
    previous: 'اسلاید قبلی',
    next: 'اسلاید بعدی',
    moveUp: 'انتقال به بالا',
    moveDown: 'انتقال به پایین',
    moveLeft: 'انتقال به چپ',
    moveRight: 'انتقال به راست',
    moveTo: 'انتقال به جایگاه',
    actions: 'عملیات',
    previousItems: 'موارد قبلی',
    nextItems: 'موارد بعدی',
    zoom: 'بزرگ‌نمایی',
    zoomIn: 'بزرگ‌نمایی بیشتر',
    zoomOut: 'کوچک‌نمایی',
    zoomReset: 'بازنشانی بزرگ‌نمایی',
    search: 'جست‌وجو',
    searchPlaceholder: 'برای جست‌وجو بنویسید',
    filter: 'فیلتر',
    clearSearch: 'پاک کردن جست‌وجو',
    noResults: 'نتیجه‌ای یافت نشد',
    issue: ({ path, message }) => `${path}: ${message}`,
    select: ({ label }) => `انتخاب ${label}`,
    reorder: ({ label }) => `تغییر ترتیب ${label}`,
    position: ({ position, count }, format) => `${format.number(position)} از ${format.number(count)}`,
    selected: (count, format) => format.count(count, { other: 'مورد انتخاب شد' }),
    results: (count, format) => format.count(count, { other: 'نتیجه' }),
    PickedUp: ({ labels, position, count }, format) => `${format.list(labels)} برداشته شد، جایگاه ${format.number(position)} از ${format.number(count)}. با کلیدهای جهت‌نما جابه‌جا کنید، برای رها کردن دوباره فشار دهید، یا برای لغو Escape را بزنید.`,
    Moved: ({ labels, position, count }, format) => `${format.list(labels)} به جایگاه ${format.number(position)} از ${format.number(count)} منتقل شد.`,
    Dropped: ({ labels, position, count }, format) => `${format.list(labels)} در جایگاه ${format.number(position)} از ${format.number(count)} رها شد.`,
    Cancelled: ({ labels, position, count }, format) => `جابه‌جایی ${format.list(labels)} لغو شد، جایگاه ${format.number(position)} از ${format.number(count)}.`,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { fa };
