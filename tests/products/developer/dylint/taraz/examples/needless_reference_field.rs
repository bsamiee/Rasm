#![cfg_attr(dylint_lib = "taraz", allow(single_impl_trait, reason = "this lint fires incidentally here and is exercised by its own fixture"))]

use core::hint::black_box;
use std::rc::Rc;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [INTERNING]

#[derive(Debug)]
struct Context<'tcx> {
    tcx: Interner<'tcx>,
    depth: usize,
}

#[derive(Clone, Copy, Debug)]
struct Interner<'tcx> {
    names: &'tcx Vec<&'tcx str>,
}

struct Walker<'cx, 'tcx> {
    cx: &'cx Context<'tcx>, //~ needless_reference_field
}

impl<'tcx> Walker<'_, 'tcx> {
    const fn interner(&self) -> Interner<'tcx> { self.cx.tcx }
}

// --- [CONFIGURATION]

#[derive(Debug)]
pub struct Settings {
    name: String,
    port: u16,
    retries: u8,
}

#[derive(Clone, Debug)]
struct Derived<'settings> {
    settings: &'settings Settings, //~ needless_reference_field
}

impl Derived<'_> {
    const fn port(&self) -> u16 { self.settings.port }
}

struct Destructured<'settings> {
    settings: &'settings Settings,
}

impl Destructured<'_> {
    const fn port(&self) -> u16 { self.settings.port }

    const fn settings(&self) -> &Settings {
        let Self { settings } = self;
        settings
    }
}

struct Exclusive<'settings> {
    settings: &'settings mut Settings,
}

impl Exclusive<'_> {
    const fn reset(&mut self) { self.settings.port = 0; }
}

#[derive(Debug)]
pub struct Exposed<'settings> {
    pub settings: &'settings Settings, //~ needless_reference_field
}

impl Exposed<'_> {
    const fn port(&self) -> u16 { self.settings.port }
}

struct Holder<'settings> {
    pointed: Rc<Pointed<'settings>>,
}

impl<'settings> Holder<'settings> {
    fn settings(&self) -> &'settings Settings { self.pointed.settings }
}

struct Lent<'settings> {
    settings: &'settings Settings,
}

impl Lent<'_> {
    const fn settings(&self) -> &Settings { self.settings }
}

struct Lifted<'settings> {
    settings: &'settings Settings,
}

impl<'settings> Lifted<'settings> {
    const fn port(&self) -> &'settings u16 { &self.settings.port }
}

struct Named<'settings> {
    settings: &'settings Settings,
}

impl Named<'_> {
    fn name(&self) -> String { self.settings.name.clone() }
}

struct Paired<'settings> {
    settings: &'settings Settings,
}

impl Paired<'_> {
    fn budget(&self) -> u32 { u32::from(self.settings.port).strict_add(u32::from(self.settings.retries)) }
}

struct Pointed<'settings> {
    settings: &'settings Settings,
}

impl Pointed<'_> {
    const fn port(&self) -> u16 { self.settings.port }
}

struct Rendered<'settings> {
    settings: &'settings Settings,
}

impl Rendered<'_> {
    fn port(&self) -> String { self.settings.port.to_string() }
}

struct Shared<'settings> {
    settings: &'settings Settings, //~ needless_reference_field
    label: &'settings str,
}

impl Shared<'_> {
    const fn label(&self) -> &str { self.label }

    const fn port(&self) -> u16 { self.settings.port }
}

struct Tagged<'settings>(&'settings Settings); //~ needless_reference_field

impl Tagged<'_> {
    const fn retries(&self) -> u8 { self.0.retries }
}

struct Unpacked<'settings>(&'settings Settings);

impl Unpacked<'_> {
    const fn retries(&self) -> u8 { self.0.retries }

    const fn settings(&self) -> &Settings {
        let Self(settings) = self;
        settings
    }
}

// --- [REPRESENTATION]

trait Width {
    type Value;
}

#[derive(Clone, Copy, Debug)]
struct Matrix {
    cells: [u64; 64],
}

struct Kernel<'matrix> {
    matrix: &'matrix Matrix,
}

impl Kernel<'_> {
    const fn cells(&self) -> [u64; 64] { self.matrix.cells }
}

struct Byte;

impl Width for Byte {
    type Value = u8;
}

struct Projected<T>
where T: Width
{
    value: T::Value,
}

struct Scoped<'value, T>
where T: Width<Value = u8>
{
    source: &'value Projected<T>, //~ needless_reference_field
}

impl<T> Scoped<'_, T>
where T: Width<Value = u8>
{
    fn value(&self) -> T::Value { self.source.value }
}

#[derive(Clone, Copy)]
#[repr(align(64))]
struct Aligned;

struct Layout {
    marker: Aligned,
    count: usize,
}

struct Referenced<'layout> {
    layout: &'layout Layout,
}

impl Referenced<'_> {
    const fn marker(&self) -> Aligned { self.layout.marker }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() {
    let names = vec!["root"];
    let context = Context { tcx: Interner { names: &names }, depth: 1 };
    let walker = Walker { cx: &context };

    let mut settings = Settings { name: "bridge".to_owned(), port: 8080, retries: 3 };
    Exclusive { settings: &mut settings }.reset();
    let shared = Shared { settings: &settings, label: "shared" };
    let exposed = Exposed { settings: &settings };
    let destructured = Destructured { settings: &settings };
    let holder = Holder { pointed: Rc::new(Pointed { settings: &settings }) };
    black_box(&(
        (walker.interner().names.len(), context.depth),
        (shared.port(), shared.label()),
        Named { settings: &settings }.name(),
        exposed.port(),
        Paired { settings: &settings }.budget(),
        Lent { settings: &settings }.settings().retries,
        (destructured.port(), destructured.settings().port),
        (holder.pointed.port(), holder.settings().retries),
        Derived { settings: &settings }.clone().port(),
    ));

    let unpacked = Unpacked(&settings);
    let layout = Layout { marker: Aligned, count: 1 };
    black_box(&(
        Kernel { matrix: &Matrix { cells: [1; 64] } }.cells(),
        *Lifted { settings: &settings }.port(),
        Tagged(&settings).retries(),
        Rendered { settings: &settings }.port(),
        (unpacked.retries(), unpacked.settings().port),
        Scoped::<Byte> { source: &Projected { value: 7 } }.value(),
        (Referenced { layout: &layout }.marker(), layout.count),
    ));
}
