# [LANGUAGE_FEATURES]

Each crate root names the gates its code uses in `#![feature(..)]`, and each integration test or example file is a crate root of its own.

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
- Fallible arms ending in a unit effect are a `try` block with that effect last, as `clippy::unit_arg` refuses `Ok(effect.await)`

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
- Defaults are constant expressions, and text defaults through `&'static str` or `Cow::Borrowed` where `String::from` fails to compile
- Crates writing a `..` literal of a foreign record enable `default_field_values`, and `Default::default()` needs no gate
- Typed dependencies (a store, a layer) enter as a parameter beside the record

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

`deref_patterns` matches through `Box`, `Rc`, `Arc`, `Vec`, `String`, and `Cow` as if each were absent, in place of a nested `match` per level:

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

`Expr` holds `Lit(i64)`, `Neg(Box<Self>)`, and `Add(Box<Self>, Box<Self>)`:
- By-value matches move out of each `Box` they pass through, a binding at a pointer position holds the pointer, and `*inner` takes its value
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
- `ConstParamTy` derives beside `PartialEq` and `Eq` over integers, `bool`, `char`, arrays, tuples, and other `ConstParamTy` types
- Float and `Option` fields refuse the derive, and a struct under `min_adt_const_params` holds fields as visible as itself
- Private fields take `adt_const_params`, and reference fields (`&'static str`) add `unsized_const_params`
- Incomplete gates (`unsized_const_params`, `explicit_tail_calls`) take `#![expect(incomplete_features, reason = "..")]` at the root
- Kinds holding data of their own are one struct per kind in a type parameter's position
- Crates naming `Quote<{ Side::Bid }>` take no gate, and the crate declaring `const SIDE: Side` takes `min_adt_const_params`
- `const FLAG: bool` read as a branch (`if FLAG`) is a `ConstParamTy` enum read by `match`, and one read as a value (`x.unwrap_or(FLAG)`) stays `bool`
- `generic_const_exprs`, `generic_const_items`, and the other incomplete const-generic gates stay off

## [06]-[CONST_EVALUATION]

Refined values built from literals evaluate in a const context, in place of a run-time constructor refusing a literal:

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
- `Result::unwrap` is not const, so `try_new(..).ok().unwrap()` reads a const `Result` under `const_result_trait_fn` and `const_trait_impl`
- Calls through `[const]` bounds (`<[T; N]>::map`, `strict_cast`, `f64::from`) take `const_trait_impl` beside their own gate
- `[..].map(const |x| ..)` takes `const_array` and `const_closures`, and builds a table typed by its invariant
- `as_const!` and `const_new::<N>()` take no gate, and a nutype predicate under `const_fn` is a const fn taking `&Inner`
- Plain values are `const` items, and constructors of owned or interior-mutable state stay functions
- `const` precedes `static`, which serves a `'static` borrow of a value needing drop or a table indexed at run time
- `LazyLock` serves a non-const initializer, and `LazyCell` a local lazy value no parallel reader shares
- Arrays repeating a non-`Copy` value are `[const { .. }; N]`
- Module-level assertions are `const { assert!(..) }` items under `const_block_items`
- `const_heap` builds a `Vec` from raw parts and has no const `push`
- `impl const Trait` and `#[derive_const(..)]` serve a trait a const context calls

## [07]-[DECLARATIVE_MACROS]

Table macros state a row per member, and internal arms default a part most rows share:

```rust
macro_rules! unit {
    (@scale) => { 1.0 };
    (@scale $scale:expr) => { $scale };
    ($($variant:ident $(= $code:literal)? => $system:ident $unit:ident $(* $scale:expr)?),+ $(,)?) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::FromRepr)]
        #[repr(i16)]
        pub enum Unit { $($variant $(= $code)?),+ }

        impl Unit {
            #[must_use]
            pub const fn measurement(self) -> Measurement { match self { $(Self::$variant => Measurement::$system),+ } }
        }

        impl From<Unit> for Length {
            fn from(value: Unit) -> Self { match value { $(Unit::$variant => Self::new::<$unit>(unit!(@scale $($scale)?))),+ } }
        }
    };
}

unit! {
    Inches = 1 => English inch,
    Feet => English foot,
    Millimeters => Metric millimeter,
    UsSurveyFeet => English meter * (1200.0 / 3937.0),
}
```

One row list emits the enum and each mapping, and a row missing from a mapping cannot exist:
- `${concat(get_, $name)}` (`macro_metavar_expr_concat`) joins idents, string literals, and unsuffixed integers into an ident with no case change
- `paste` stays only where a generated name changes case
- `${count}`, `${index}`, `${len}`, `${ignore}`, and `$$` take `macro_metavar_expr`
- `attr()` rules (`macro_attr`) replace impls each stating one per-type fact with one attribute stating only that fact
- `derive()` rules (`macro_derive`) take no helper attributes, so a derive selecting fields stays a proc macro
- `$g:guard` (`macro_guard_matcher`) forwards a match guard, and a macro never emits bare match arms
- Internal arms default in expression position alone, as a variant list cannot default through an arm
- Macros restating a struct's fields destructure it with no `..`, so a missing field fails to compile
- Generated type parameters are UpperCamel, as `non_camel_case_types` checks them
- `#[macro_export]` macros reach items by `$crate::`, crate-local macros are imported by `pub(crate) use`, and `decl_macro` stays unused

## [08]-[RESTRICTIONS]

`mut_restriction` (`pub mut(self) field`) and `impl_restriction` (`pub impl(crate) trait`) narrow one capability of an item that stays visible:
- Struct literals of a `mut(self)` field compile only inside its module, so the constructor stays the one path in
- Parsers built on `syn` refuse `mut(..)` and `impl(..)`, and records carrying such a derive keep private fields
- Trait aliases take no `impl(..)`, and traits a blanket impl already closes need no restriction
- `final fn` (`final_associated_functions`) marks a provided trait method no implementor overrides

## [09]-[GATES]

Gates follow the calls in each crate root, and a gate whose last use goes fails `unused_features`. `let_chains`, `if_let_guard`, `bool_to_result`, `debug_closure_helpers`, `fmt_from_fn`, and `int_format_into` are stable and take no gate:

| [INDEX] | [GATE]                                  | [STATE]                                 |
| :-----: | :-------------------------------------- | :-------------------------------------- |
|  [01]   | `deref_patterns`                        | Gate, also over `&Vec` slice patterns   |
|  [02]   | `gen_blocks`                            | Gate, `gen` blocks and `gen fn`         |
|  [03]   | `integer_casts`                         | Gate, `strict_cast` and `checked_cast`  |
|  [04]   | `nonpoison_mutex`, `sync_nonpoison`     | Gate, with `lock_value_accessors`       |
|  [05]   | `guard_patterns`                        | Off, MIR treats a nested guard as total |
|  [06]   | `postfix_match`                         | Unused, prefix `match` reads first      |
|  [07]   | `box_patterns`, `string_deref_patterns` | Removed, `deref_patterns` covers both   |
|  [08]   | `specialization`, `min_specialization`  | Off, layering through local traits      |
