# [LANGUAGE_FEATURES]

## [01]-[TRY_BLOCKS]

`try` blocks (`try_blocks`) wrap their final expression in `Some` or `Ok`, in place of an immediately called closure or a helper function:

```rust
#[must_use]
pub fn stops(catalog: &Catalog, order: &Order) -> Vec<(Sku, Option<Stop>)> {
    order
        .lines
        .iter()
        .map(|line| {
            (line.sku, try {
                let bin = catalog.bins.get(&line.sku)?;
                let zone = catalog.zones.get(&bin.aisle)?;
                Stop { zone: zone.id, shelf: bin.shelf.checked_add(zone.offset)? }
            })
        })
        .collect()
}
```

Outcomes paired with their key are a `try` block inside the pair, and a line with no bin, no zone, or an overflowing shelf pairs with `None`:
- Plain `try` blocks convert no error, every `?` operand holding the block's own error type even under a typed `let`
- Blocks whose `?` operands differ in error type are `try bikeshed Result<Stop, PickError> { .. }` under `try_blocks_heterogeneous`
- Heterogeneous blocks convert each `?` through the error's `From` impls (`#[from]`), in place of a trailing `map_err`
- `Result<(), E>` bodies end in their unit effect inside `try { sent?; effect.await }`, as `Ok(effect.await)` passes a unit argument

## [02]-[DEFAULT_FIELD_VALUES]

`default_field_values` states each default on its field, in place of a hand-written `impl Default` or a `new` restating every field:

```rust
#[derive(Debug, Clone, PartialEq, Eq, Default, Deserialize)]
#[serde(default)]
pub struct Wrap {
    pub width: Option<NonZero<u16>> = None,
    pub indent: u8 = 4,
}

#[derive(Debug, Clone)]
pub struct Layout {
    pub title: String,
    pub wrap: Wrap = Wrap { .. },
    pub newline: &'static str = cfg_select! { windows => "\r\n", _ => "\n" },
}
```

`Layout { title, wrap: Wrap { width: Some(columns), .. }, .. }` sets a title and wraps at the `columns` a caller read from its terminal:
- Required fields (`title`) take no default and appear in every literal, and their record derives no `Default` filling them with an empty value
- `#[derive(Default)]` reads each declared default, and a container-level `#[serde(default)]` decodes a missing field to it
- Field-level `#[serde(default)]` decodes a missing field to its type's `Default` (`0` for `indent`) in place of the declared value
- Defaults are const expressions, so a text default is a `&'static str` or `Cow::Borrowed`, as `String::from` is not const
- `derive_more` derives refuse a record holding field defaults, as its `syn` parses none, and std and serde derives read them

## [03]-[ASSOCIATED_IMPL_TRAIT]

`impl_trait_in_assoc_type` names the `async` block or closure chain a method builds as its trait's associated type, in place of a boxed future:

```rust
impl Service<Query> for Answering {
    type Response = Answer;
    type Error = IndexError;
    type Future = impl Future<Output = Result<Answer, IndexError>>;

    fn poll_ready(&mut self, _: &mut Context<'_>) -> Poll<Result<(), IndexError>> { Poll::Ready(Ok(())) }

    fn call(&mut self, req: Query) -> Self::Future {
        let index = Arc::clone(&self.index);
        async move { index.lookup(req).await }
    }
}
```

`Answering` holds `index: Arc<Index>`, and an `IntoIterator::IntoIter` names its closure chain the same way:
- Auto traits of the hidden type leak, and a consumer bounding `S::Future: Send` accepts it with no bound declared
- Hidden types capture only the impl's parameters, and state the block reads moves in (`Arc::clone`), a borrow of `self` failing to compile

## [04]-[DEREF_PATTERNS]

By-value matches under `deref_patterns` move out of each `Box` they pass through, a binding at a pointer position holding the pointer:

```rust
#[must_use]
pub fn rewritten(expr: Expr) -> Expr {
    match expr {
        Expr::Neg(Expr::Neg(inner)) => *inner,
        Expr::Neg(Expr::Lit(value)) if let Some(negated) = value.checked_neg() => Expr::Lit(negated),
        unchanged @ (Expr::Lit(_) | Expr::Neg(Expr::Lit(_) | Expr::Add(_, _)) | Expr::Add(_, _)) => unchanged,
    }
}
```

`Expr` holds `Lit(i64)`, `Neg(Box<Self>)`, and `Add(Box<Self>, Box<Self>)`, and `*inner` takes the value `inner`'s box holds:
- Matches through `Vec`, `Rc`, or `Arc` move no non-`Copy` field out, and a match over a reference to one binds each field by reference
- String literal patterns match a `String`, a `Box<str>`, or a `Cow<str>`, and slice patterns match a `Vec`

## [05]-[CONST_PARAMETERS]

`min_adt_const_params` takes a type deriving `ConstParamTy` as a const parameter, in place of a marker type per kind:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq, ConstParamTy)]
pub enum Side {
    Bid,
    Ask,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Quote<const SIDE: Side> {
    pub price: Decimal,
    pub size: u32,
}

#[must_use]
pub fn improves<const SIDE: Side>(quote: &Quote<SIDE>, best: &Quote<SIDE>) -> bool {
    match SIDE {
        Side::Bid => quote.price > best.price,
        Side::Ask => quote.price < best.price,
    }
}
```

`Quote<{ Side::Bid }>` names a bid, braces around the variant, and a bid passed where an ask belongs fails to compile:
- `ConstParamTy` derives beside derived `PartialEq` and `Eq` over integers, `bool`, `char`, `()`, arrays, tuples, and other `ConstParamTy` types
- Float and `Option` fields refuse the derive
- Fields less visible than their struct and `#[non_exhaustive]` types take `adt_const_params`
- Reference fields (`&'static str`) take `unsized_const_params` beside `adt_const_params`
- Kinds holding data of their own are one struct per kind in a type parameter's position
- Use a const parameter when the choice determines a type or specializes a kernel. If every specialization runs the same algorithm, bind its ordering, units, or coefficients once and pass those values to the shared body

## [06]-[CONST_EVALUATION]

Const items, field defaults, and `const { .. }` arguments run refined constructors on their literals at build time:

```rust
#[nutype(const_fn, validate(finite, greater = 0.0, less = 1.0), derive(Debug, Clone, Copy, PartialEq, PartialOrd))]
pub struct Confidence(f64);

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Sampling {
    pub batch: NonZero<usize> = NonZero::new(256).unwrap(),
    pub tolerance: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-9),
    pub confidence: Confidence = Confidence::try_new(0.95).ok().unwrap(),
    pub retries: BoundedU8<1, 8> = BoundedU8::const_new::<3>(),
}

const RINGS: [NonZero<usize>; 4] = [6, 12, 18, 24].map(const |count| NonZero::new(count).unwrap());
const DEEPEST: u8 = usize::MAX.ilog(8).strict_cast::<u8>();
```

Literals out of range fail the build at their default, constant, or table:
- `Result::unwrap` is not const, and a const `Result` unwraps through `.ok().unwrap()` (`const_result_trait_fn`)
- Const calls through a `[const]` bound (`<[T; N]>::map`, `strict_cast`, `f64::from`) take `const_trait_impl` beside the callee's own gate
- Tables built per element are `[..].map(const |x| ..)` (`const_array`, `const_closures`), each element typed by its invariant
- `as_const!` takes any const float expression, `as_const!(<Type>, f32, <expr>)` building an `f32` value
- Nutype predicates under `const_fn` are `const fn` items taking `&Inner`
- State each use mutates (an atomic, a cell, a lock) is a `static` or a function's result, as each use of a `const` is a fresh copy
- `static` holds a value a `'static` borrow reads (one needing drop, a table indexed at run time), in a `LazyLock` for a non-const initializer
- `LazyCell` holds a local lazy value no parallel reader shares
- Arrays repeating a non-`Copy` value are `[const { .. }; N]`
- Module-level assertions are `const { assert!(..) }` items under `const_block_items`
- `const_heap` makes `Vec::with_capacity` and `push` const, and `const_make_global` turns the built `Vec` into the `&'static [T]` a `const` holds
- Traits a const context calls are `const trait` items, implemented by `const impl Trait for T` or `#[derive_const(..)]`

Literals refused at run time rebuild to their build-time form, and counts read at run time decode once into the type their work reads:

| [INDEX] | [FOUND]                                                     | [REBUILD]                                                       |
| :-----: | :---------------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `fn tolerance() -> Result<StrictlyPositiveFinite, Failure>` | `const TOLERANCE: StrictlyPositiveFinite = as_const!(..)`       |
|  [02]   | `NonZero::new(10).ok_or(Missing::NonZero)?`                 | `const { NonZero::new(10).unwrap() }` at its argument           |
|  [03]   | `(extra > 0).then(\|\| grown(extra)).transpose()`           | `NonZero::new(extra).map(grown).transpose()`, `grown` taking it |
|  [04]   | `use typed_floats::tf64::<Type>;` read by `as_const!` alone | Import deleted, as `as_const!` resolves `$crate::<Type>`        |

## [07]-[DECLARATIVE_MACROS]

Table macros state a row per member, and internal arms default a part most rows share:

```rust
macro_rules! length_unit {
    (@scale) => { 1.0 };
    (@scale $scale:expr) => { $scale };
    ($($variant:ident $(= $code:literal)? => $system:ident $unit:ident $(* $scale:expr)?),+ $(,)?) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::FromRepr)]
        #[repr(i16)]
        pub enum LengthUnit { $($variant $(= $code)?),+ }

        impl LengthUnit {
            #[must_use]
            pub const fn measurement(self) -> Measurement { match self { $(Self::$variant => Measurement::$system),+ } }
        }

        impl From<LengthUnit> for Length {
            fn from(value: LengthUnit) -> Self { match value { $(LengthUnit::$variant => Self::new::<$unit>(length_unit!(@scale $($scale)?))),+ } }
        }
    };
}

length_unit! {
    Inches = 1 => English inch,
    Feet => English foot,
    Millimeters => Metric millimeter,
    UsSurveyInches => English meter * (100.0 / 3937.0),
}
```

One row list emits the enum and each mapping, and a row missing from a mapping cannot exist:
- `${concat(get_, $name)}` (`macro_metavar_expr_concat`) joins idents, string literals, and unsuffixed integers into one ident
- Generated names changing case take `paste`, as `${concat}` keeps each part's case
- `${count}`, `${index}`, `${len}`, `${ignore}`, and `$$` take `macro_metavar_expr`
- `derive()` rules (`macro_derive`) take no helper attributes, so a derive selecting fields stays a proc macro
- `$g:guard` (`macro_guard_matcher`) forwards a match guard into an arm the macro writes whole, as a macro call expands to no bare arm
- Internal arms default in expression position alone, as a variant list cannot default through an arm
- Macros restating a struct's fields destructure it with no `..`, so a missing field fails to compile
- Crate-local macros take a path through `pub(crate) use <macro>;` after their definition

Exported macros build their result in the defining crate and read the package of their caller:

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Build {
    pub package: &'static str,
    pub version: &'static str,
}

#[macro_export]
macro_rules! build {
    () => {
        $crate::build::Build { package: ::core::env!("CARGO_PKG_NAME"), version: ::core::env!("CARGO_PKG_VERSION") }
    };
}
```

Public module `build` declares both, and `<crate>::build!()` names the calling package, as Cargo sets each variable per crate it compiles:
- `#[macro_export]` places a macro at the crate root whatever module declares it
- `$crate` paths take the caller's visibility, so each item behind one is public along its whole path
- Items and macros spelled without a root resolve at the call site, where a caller's own `env!` replaces the built-in one
- Dependency types an exported signature names are re-exported and read as `$crate::<Type>`, as `::<dependency>::<Type>` needs a row in every caller
- Dependency types no signature names stay behind a public function the expansion calls

## [08]-[RESTRICTIONS]

Restrictions narrow one capability of an item that stays visible:
- Struct literals naming a `mut(..)` field compile only inside the restriction's scope, so the module's constructor stays the one path in
- `final fn` (`final_associated_functions`) marks a provided trait method no implementor overrides

## [09]-[GATES]

Each crate root names in `#![feature(..)]` the gates its own code uses, and each integration test, bench, or example file is a crate root:
- Edits removing a gated construct's last use delete its gate in the same change, as `unused_features` reports an orphan gate
- Incomplete gates (`unsized_const_params`, `explicit_tail_calls`) take `#![expect(incomplete_features, reason = "<cause>")]` at their root
- `syn`-parsed attribute macros (`#[property_test]`) refuse `gen` and `try bikeshed` blocks and drop the item, so a plain fn it calls holds them

Gates no named call decides take these states:

| [INDEX] | [GATE]                 | [STATE]                                                           |
| :-----: | :--------------------- | :---------------------------------------------------------------- |
|  [01]   | `deref_patterns`       | On for a slice or string literal pattern over a `Vec` or `String` |
|  [02]   | `default_field_values` | On in each crate writing a `..` literal of a foreign record       |
|  [03]   | `macro_attr`           | On in each crate applying a foreign `attr()` rule                 |
|  [04]   | `min_adt_const_params` | On in each crate deriving `ConstParamTy`                          |
|  [05]   | `guard_patterns`       | Off, MIR lowers a nested guard pattern as matching every value    |
|  [06]   | `postfix_match`        | Off, prefix `match` reads first                                   |
|  [07]   | `decl_macro`           | Off, `macro_rules!` serves every macro                            |
