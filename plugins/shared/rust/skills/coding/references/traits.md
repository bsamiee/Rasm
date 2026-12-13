# [TRAITS]

## [01]-[CAPABILITIES]

`#[auto_impl]` forwards a trait from each listed pointer type to its pointee, and `where Self: Sized` keeps a generic default off the vtable:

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

`keep_default_for` runs the default body on each listed proxy in place of forwarding it to the pointee:
- Generated impls take `T: ?Sized` unless a method they forward takes `self`, returns `Self`, or bounds `Self: Sized`
- `Box<dyn Codec<Value = Reading, Error = CodecError> + Send + Sync>` implements `Codec` through that relaxation and runs `decode_all` itself
- `Fn` proxies let a closure implement a trait of one method and no associated item, and `&` or `Box` beside `Fn` overlap it

## [02]-[ASSOCIATED_TYPE_BOUNDS]

Bounds fix one associated type and constrain another in one clause, with no type parameter naming it:

```rust
pub fn stored<C>(codec: &C, frames: &[Vec<u8>]) -> Result<Vec<Reading>, NEVec<StoreError>>
where C: Codec<Value = Reading, Error: Into<StoreError>> {
    codec.decode_all(frames).ok().map_err(|errors| errors.into_nonempty_iter().map(Into::into).collect())
}
```

`StoreError` converts from each codec's error, and a boxed, shared, or borrowed codec passes `C` through the proxy impls:
- `Item: AsRef<[u8]>` and `Error: Into<StoreError>` hold in `where` clauses, generic parameters, and `impl Trait` in either position
- `dyn` types refuse an associated type bound, and a `dyn` holder names the type with `=`

## [03]-[ASYNC_CAPABILITIES]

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

One `mirrored` serves a concrete archive, a `&DynArchive<'_>`, and a `Box<DynArchive<'_>>`, its future `Send` in each case:
- Traits whose dynamic values reach spawned tasks state `Send + Sync` as supertraits and `+ Send` on each future
- `new_box`, `new_arc`, and `new_rc` erase an owned value, and `from_box`, `from_ref`, and `from_mut` an existing pointer, with no implicit coercion
- Bridge impls cover `Box<T>`, `&mut T` where every receiver borrows, and `&T` where each is `&self`, all over `T: ?Sized`
- `bridge(dyn)` or `bridge(none)` replaces the bridge impls where a crate's own impl overlaps them
- `where Self: Sized` fails to compile under `dynosaur`, and a generic default method belongs to an `auto_impl` trait
- `dynosaur` copies a public trait into a private module, and crates denying `unreachable_pub` set its `#[expect]` on the declaring module

## [04]-[BOUND_SETS]

Trait aliases (`trait_alias`) name a conjunction of two or more bounds that recurs, and a single bound is written at each use:

```rust
pub trait Objective<E> = FnMut(&[f64], Option<&mut [f64]>) -> Result<f64, E>;
pub trait Network = IntoNodeIdentifiers + IntoEdgeReferences + NodeIndexable + GraphProp<EdgeType = Undirected>;
```

`Objective` renames one bound and goes, and `Network` stays:
- Projection aliases (`type Failure<G> = NetworkError<G::NodeId>`) are written out at each use
- Where-clauses on a type other than `Self` (`for<'v> &'v V: VectorRef<V>`) stay written out, as an alias implies none

## [05]-[DELEGATION]

Trait impls forwarding two or more methods to one field's impl of the same trait take one `reuse` item (`fn_delegation`):

```rust
impl Write for Session {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> { Write::write(&mut self.stream, bytes) }
    fn flush(&mut self) -> io::Result<()> { Write::flush(&mut self.stream) }
}
```

```rust
impl Write for Session {
    reuse Write::{write, flush} { &mut self.stream }
}
```

Target blocks yield the exact receiver (`&mut self.stream`, `&*self.boxed`), and `reuse` lowers to a path call with no autoref:
- Methods returning `impl Trait` or declared `async` stay hand-written, as the inherited signature names the impl's own opaque type
- Forwarders to inherent methods stay hand-written, as the inherited signature names the callee type
- Single forwarders, bodies adding logic, and glob `reuse Trait::*` over methods left at their defaults stay out

## [06]-[LAYERING]

Overlapping impls layer through a local primitive trait and a blanket bridge, with `specialization` off:

```rust
pub trait Simple: Sized {
    fn encode(&self) -> String;
    fn decode(text: &str) -> Result<Self, CodecError>;
}

impl<T> Codec for T where T: Simple { .. }
impl Codec for () { .. }
impl<T> Codec for Option<T> where T: Codec { .. }
```

Coherence reasons negatively over local traits inside the crate, so `()` and `Option<T>` implement `Codec` beside the bridge:
- Primitive impls on foreign types (a quantity, a color) write their own `encode`, as `Simple: Display` fails for them
- Default methods under `where Self: Display` are uncallable from a `T: Simple` caller

## [07]-[DIAGNOSTICS]

`#[diagnostic::on_unimplemented]` names the bound a consumer meets where E0277 would name a bridge trait it never implements:
- Exported open traits a consumer implements directly already appear in E0277, and take no message
- `#[diagnostic::do_not_recommend]` on a blanket impl hides a bound chain that misleads
- Both attributes are stable, and `on_const`, `on_move`, `on_unknown`, and `on_type_error` stay gated
