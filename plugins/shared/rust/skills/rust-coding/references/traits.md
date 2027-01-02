# [TRAITS]

## [01]-[IMPLEMENTATIONS]

Hand-written impls follow their trait's declaration, keeping its parameter names (`value`, `f`, `other`, `state`) over role names and doing the work its contract states alone:

| [INDEX] | [FOUND]                                                   | [REBUILD]                                                           |
| :-----: | :-------------------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | `fn from(error: E)`, `fn fmt(&self, formatter: ..)`       | `fn from(value: E)`, `fn fmt(&self, f: ..)`, body reading new name  |
|  [02]   | Body working past its contract (`Clone` evicting a cache) | Contract alone (derived `Clone`), extra work a named fn caller runs |

## [02]-[CAPABILITIES]

Capability traits consumers hold behind a pointer take `#[auto_impl]`, forwarding each method from every listed pointer type to its pointee, and a generic default takes `where Self: Sized` to stay off the vtable:

```rust
#[auto_impl(&, Arc, Box)]
pub trait Codec {
    type Value;
    type Error;

    fn decode(&self, bytes: &[u8]) -> Result<Self::Value, Self::Error>;

    #[auto_impl(keep_default_for(&, Arc, Box))]
    fn decode_all<I>(&self, frames: I) -> Validated<Vec<Self::Value>, Self::Error>
    where
        I: IntoIterator<Item: AsRef<[u8]>>,
        Self: Sized,
    {
        frames.into_iter().map(|frame| self.decode(frame.as_ref())).collect()
    }
}
```

`keep_default_for` runs the default body on each listed proxy in place of forwarding it, exempting that method from the `Sized` test:
- Generated impls take `T: ?Sized`, reaching `Box<dyn Codec<..>>`, unless a forwarded method takes `self`, returns `Self`, or bounds `Self: Sized`
- `Fn` proxies serve a one-method trait with no associated item, and a `&` or `Box` proxy beside one overlaps a closure's own `Fn` impls

## [03]-[ASSOCIATED_TYPE_BOUNDS]

Bounds fix one associated type and constrain another in one clause, in `where` clauses, generic parameters, and `impl Trait`, with no type parameter naming it:

```rust
pub fn stored<C>(codec: &C, frames: &[Vec<u8>]) -> Result<Vec<Reading>, NEVec<StoreError>>
where C: Codec<Value = Reading, Error: Into<StoreError>> {
    codec.decode_all(frames).ok().map_err(|errors| errors.into_nonempty_iter().map(Into::into).collect())
}
```

Fix exposed associated types with `=` on a trait object. Coerce a borrowed object directly to a required supertrait.

Put extra bounds on the view a generic associated type supplies. This search needs reverse traversal only for the borrow it receives.

```rust
use kurbo::{PathEl, Point, Shape};

pub fn last_start<'path, S>(shape: &'path S, tolerance: f64) -> Option<Point>
where
    S: Shape,
    S::PathElementsIter<'path>: DoubleEndedIterator,
{
    shape.path_elements(tolerance).rev().find_map(|element| match element {
        PathEl::MoveTo(point) => Some(point),
        _ => None,
    })
}
```

`Shape` fixes the iterator item to `PathEl`. Each shape chooses the iterator. Use `for<'a>` when the operation must work for every borrow, including one created inside the function.

When each item borrows the source's current scratch storage, index the associated item by the borrow of `self`.

```rust
use std::io::{self, BufRead};

trait Records {
    type Record<'a> where Self: 'a;
    fn next(&mut self) -> io::Result<Option<Self::Record<'_>>>;
}

struct Lines<R> {
    input: R,
    line: String,
}

impl<R: BufRead> Records for Lines<R> {
    type Record<'a> = &'a str where Self: 'a;

    fn next(&mut self) -> io::Result<Option<&str>> {
        self.line.clear();
        let read = self.input.read_line(&mut self.line)?;
        Ok((read != 0).then_some(self.line.as_str()))
    }
}
```

Each line includes any delimiter and is borrowed until the next call can reuse the buffer. A blank line is a record. Use ordinary `Iterator` if an item can borrow the original input while subsequent calls continue, as with shared slices or disjoint mutable slices. To erase a lending source behind `dyn`, expose an object-safe operation that consumes the loan in a callback. An associated type family with lifetime parameters keeps the original trait out of `dyn`.

## [04]-[ASYNC_CAPABILITIES]

`dynosaur` gives a trait returning futures a dynamic type, boxing each future with the bounds its method states:

```rust
#[dynosaur::dynosaur(pub DynArchive = dyn(box) Archive)]
pub trait Archive: Send + Sync {
    fn put(&self, key: &str, bytes: &[u8]) -> impl Future<Output = Result<(), ArchiveError>> + Send;
}

pub async fn mirrored(primary: &(impl Archive + ?Sized), replica: &(impl Archive + ?Sized), key: &str, bytes: &[u8]) -> Result<(), NEVec<ArchiveError>> {
    let (first, second) = future::join(primary.put(key, bytes), replica.put(key, bytes)).await;
    Validated::from(first).map2(second.into(), |(), ()| ()).ok()
}
```

Consumers take `&(impl Archive + ?Sized)`, so one `mirrored` serves a concrete archive, a `&DynArchive<'_>`, and a `Box<DynArchive<'_>>`, its future `Send` in each case:
- Traits whose dynamic values reach spawned tasks take `Send + Sync` supertraits and `impl Future<..> + Send` returns over `async fn`
- `new_<pointer>` erases an owned value and `from_<pointer>` an existing pointer, as no pointer coerces to the dynamic type
- Bridge impls cover `Box<T>`, `&mut T` where every receiver borrows, and `&T` where each is `&self`, all over `T: ?Sized`
- `bridge(dyn)` or `bridge(none)` replaces the bridge impls where a crate's own impl overlaps them
- `dynosaur` refuses `where Self: Sized`, a by-value `self`, and type-generic methods, which sit on the trait's `<Trait>Ext`

## [05]-[BOUND_SETS]

Trait aliases (`trait_alias`) name a conjunction of bounds more than one item states:

```rust
pub trait Network = IntoNodeIdentifiers + IntoEdgeReferences + NodeIndexable + GraphBase<NodeId: Ord + Hash, EdgeId: Ord + Hash>;
```

Aliases imply bounds on `Self` and its associated types (`NodeId: Ord`), and a where-clause on another type (`for<'v> &'v V: VectorRef<V>`) is written at each use:

| [INDEX] | [FOUND]                                                                      | [REBUILD]                                          |
| :-----: | :--------------------------------------------------------------------------- | :------------------------------------------------- |
|  [01]   | Alias of one bound (`trait Objective<E> = FnMut(&[f64]) -> Result<f64, E>;`) | `impl FnMut(&[f64]) -> Result<f64, E>` at each use |

## [06]-[DELEGATION]

Trait methods whose body calls the same method on one field's impl of the trait are one `reuse` item per field (`fn_delegation`):

```rust
impl Write for Session {
    reuse Write::{write, flush} { &mut self.stream }
}
```

Target blocks yield the exact receiver (`&mut self.stream`, `&*self.boxed`), as `reuse` lowers to a path call with no autoref:
- Methods returning `impl Trait` or declared `async` stay hand-written, as the inherited signature names the impl's own opaque type
- Forwarders to inherent methods stay hand-written, as the inherited signature names the callee type
- Glob `reuse Trait::*` forwards provided methods too, replacing each default the impl kept

## [07]-[LAYERING]

Impls overlapping a blanket impl layer through a local primitive trait and a blanket bridge, in place of `specialization`:

```rust
pub trait Field: Sized {
    fn encode(&self) -> Option<String>;
    fn decode(text: Option<&str>) -> Result<Self, FieldError>;
}

pub trait Scalar: Sized {
    fn encode(&self) -> String;
    fn decode(text: &str) -> Result<Self, FieldError>;
}

impl<T> Field for T
where T: Scalar
{
    fn encode(&self) -> Option<String> { Some(Scalar::encode(self)) }
    fn decode(text: Option<&str>) -> Result<Self, FieldError> { text.ok_or(FieldError::Missing).and_then(<T as Scalar>::decode) }
}

impl<T> Field for Option<T>
where T: Field
{
    fn encode(&self) -> Option<String> { self.as_ref().and_then(Field::encode) }
    fn decode(text: Option<&str>) -> Result<Self, FieldError> { text.map(|held| T::decode(Some(held))).transpose() }
}
```

Only the defining crate can implement `Scalar` for `Option<T>`. Downstream crates can implement it for `Box<Local>` because `Box` is fundamental and `Local` belongs to them.

- `encode` stays required, as a `Display` supertrait shuts out foreign types (a quantity) and a `Self: Display` default fails `T: Scalar` callers

## [08]-[DIAGNOSTICS]

Diagnostic attributes steer E0277 toward the trait a consumer implements:
- `#[diagnostic::on_unimplemented]` on a trait consumers never implement (a bridge, a sealed trait) names the trait they implement in its place
- `#[diagnostic::do_not_recommend]` on a blanket impl stops E0277 from naming a bound inside it that the consumer cannot meet
- Open traits a consumer implements directly take no message, as E0277 already names them
