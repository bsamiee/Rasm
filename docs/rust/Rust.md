# Rust

Edition 2024 is the baseline for capture and temporary scopes. On December 19, 2026, the published stable release is Rust 1.100.1 and the nightly reference is rustc `1.103.0-nightly (f80689d74)`. A later stabilization annotation in nightly source identifies the release line for that operation. Language gates, library gates, const stabilization and compiler flags govern separate uses. [Edition 2024](https://doc.rust-lang.org/edition-guide/rust-2024/index.html) · [Stable release history](https://github.com/rust-lang/rust/blob/1.100.1/RELEASES.md) · [December compiler and library source](https://github.com/rust-lang/rust/tree/f80689d74)

## Final encodings and interpreter-selected representations

### Object algebras and representation polymorphism

`motif` describes two disks and their union. The caller chooses an interpreter by supplying `G`, and the implementation of `Geometry` chooses the representation of every intermediate result. The same term can compute a support value, build a spatial index or emit instructions.

```rust
type V = [f64; 2];

trait Geometry {
    type Shape;

    fn disk(&self, r: f64) -> Self::Shape;
    fn translate(&self, delta: V, s: Self::Shape) -> Self::Shape;
    fn union(&self, a: Self::Shape, b: Self::Shape) -> Self::Shape;
}

fn motif<G: Geometry>(g: &G, r: f64, delta: V) -> G::Shape {
    g.union(g.disk(r), g.translate(delta, g.disk(r)))
}
```

The operations form the **signature**, `G::Shape` is its **carrier**, and an implementation supplies an interpretation. The term is a **final encoding** of a single-sorted language. It can evaluate without allocating a syntax tree. Declare new operations in extension traits over a common carrier family. A term requiring clipping adds a clipping bound, and an evaluator that interprets only unions remains usable for the original term. The **expression problem** is whether new operations and new interpreters can be added independently. Adding a required method to the original trait expands every implementation's contract.

### Support functions as abstract interpretation

For fixed direction `d`, `h(S,d) = sup { d · p | p ∈ S }` maps union to maximum and translation to addition of a dot product. The two operations close over a single scalar, so the interpreter can discard geometry at every node. The identities use exact arithmetic. The implementation uses rounded operations on finite inputs and assumes nonnegative radii and finite intermediates.

```rust
struct Support(V);

impl Geometry for Support {
    type Shape = f64;

    fn disk(&self, r: f64) -> f64 {
        r * self.0[0].hypot(self.0[1])
    }

    fn translate(&self, [x, y]: V, s: f64) -> f64 {
        self.0[0].mul_add(x, self.0[1].mul_add(y, s))
    }

    fn union(&self, a: f64, b: f64) -> f64 {
        a.max(b)
    }
}
```

Four axis directions give an axis-aligned bounding box. All directions identify the closed convex hull, so a point in the gap between disjoint disks is indistinguishable from a point in their hull. Addition of an intersection operation requires a richer carrier for exact supports. Taking the minimum of the two supports gives an upper bound on the intersection's support.

### Product algebras and the banana split law

Pair the interpreters operation by operation and send each the corresponding child projection. The **banana split law** equates the resulting fold with the pair of separate folds on a finite tree under the pure algebra laws.

```rust
impl<A: Geometry, B: Geometry> Geometry for (A, B) {
    type Shape = (A::Shape, B::Shape);

    fn disk(&self, r: f64) -> Self::Shape {
        (self.0.disk(r), self.1.disk(r))
    }

    fn translate(&self, d: V, (x, y): Self::Shape) -> Self::Shape {
        (self.0.translate(d, x), self.1.translate(d, y))
    }

    fn union(&self, (a, b): Self::Shape, (c, d): Self::Shape) -> Self::Shape {
        (self.0.union(a, c), self.1.union(b, d))
    }
}

fn extent(r: f64, delta: V, [x, y]: V) -> (f64, f64) {
    let (neg_min, max) = motif(&(Support([-x, -y]), Support([x, y])), r, delta);
    (-neg_min, max)
}
```

A single traversal performs both sets of arithmetic. The same construction can pair instruction emission with a cost estimate. If emission consults cost before choosing a representation, use a **zygomorphism** whose main algebra receives auxiliary child summaries. A product of effectful interpreters interleaves their calls. Separate traversals can therefore observe different log order, failure order and peak allocation.

### Indexed carriers and higher-order abstract syntax

A **generic associated type** (GAT) indexes the carrier by object-language type. `select` requires a Boolean condition and alternatives with the same index. `bind` asks the interpreter to supply the value seen in the body. A GAT can erase its index, so keeping `E<bool>` distinct from `E<f64>` is a property of the interpretation.

```rust
trait Terms {
    type E<T>;

    fn lt(&self, a: Self::E<f64>, b: Self::E<f64>) -> Self::E<bool>;
    fn select<T>(
        &self, p: Self::E<bool>,
        yes: impl FnOnce() -> Self::E<T>,
        no: impl FnOnce() -> Self::E<T>,
    ) -> Self::E<T>;
    fn bind<A, B>(
        &self, value: Self::E<A>,
        body: impl FnOnce(Self::E<A>) -> Self::E<B>,
    ) -> Self::E<B>;
}
```

With `type E<T> = T`, an evaluator calls the selected thunk. With `type E<T> = NodeId<T>`, a compiler can call both thunks to build two blocks and emit a conditional transfer. An incidental host effect in a thunk thus runs at interpretation or construction time, depending on the backend. An operation in the signature lets each interpreter assign its own execution semantics to the effect. Passing a bound variable into a host closure is **higher-order abstract syntax** (HOAS). `FnOnce` limits the number of body invocations. A reusable node ID, a borrowable value or an explicit duplication operation determines whether the program can refer to the variable twice.

[Typed final interpreters](https://okmij.org/ftp/tagless-final/) · [Generic associated types](https://doc.rust-lang.org/reference/items/associated-items.html#associated-types) · [A real associated result family in Serde](https://docs.rs/serde/latest/serde/trait.Serializer.html) · [Tupling laws](https://maartenfokkinga.github.io/utwente/mmf91m.pdf)

## Recursive data and fusion

### Initial algebras and base functors

An **initial encoding** gives a compiler an inspectable term for structural equality, reordering or serialization. Abstract `Layer<R>` over the recursive position. `Box<Tree>` gives each child a boxed owner, `Id` gives children arena identity, and `A` gives the algebra their interpreted results. The variants describe one layer in all three representations.

```rust
enum Layer<R> {
    Disk(f64),
    Translate(V, R),
    Union(R, R),
}

impl<R> Layer<R> {
    fn map<T>(self, mut f: impl FnMut(R) -> T) -> Layer<T> {
        match self {
            Self::Disk(r) => Layer::Disk(r),
            Self::Translate(d, a) => Layer::Translate(d, f(a)),
            Self::Union(a, b) => Layer::Union(f(a), f(b)),
        }
    }
}

struct Tree(Layer<Box<Tree>>);
```

`Tree ≅ Layer<Box<Tree>>` closes the recursive type. The base functor's `map` isolates knowledge of which variant fields are children. Its laws use pure, total transformations. With `FnMut`, visiting the left child first is observable.

### Hylomorphisms and deforestation

An algebra collapses one interpreted layer as `Layer<A> → A`. A coalgebra expands a seed as `S → Layer<S>`. A **hylomorphism** composes them without constructing an intermediate tree. Each activation retains the pending work for its layer.

```rust
fn hylo<S, A>(
    seed: S,
    expand: &impl Fn(S) -> Layer<S>,
    reduce: &impl Fn(Layer<A>) -> A,
) -> A {
    reduce(expand(seed).map(|s| hylo(s, expand, reduce)))
}

fn interpret<G: Geometry>(g: &G, layer: Layer<G::Shape>) -> G::Shape {
    match layer {
        Layer::Disk(r) => g.disk(r),
        Layer::Translate(d, s) => g.translate(d, s),
        Layer::Union(a, b) => g.union(a, b),
    }
}
```

`hylo(tree, &|t: Tree| t.0.map(|p| *p), &|n| interpret(&g, n))` is a catamorphism over an owned tree. A procedural seed can instead subdivide a region until its error estimate meets a tolerance and interpret each leaf immediately. The coalgebra supplies a terminating descent. Native stack depth still follows the longest dependency chain, and two visits to the same seed expand it twice.

| Scheme | Information available at a node | Consequence |
|---|---|---|
| **Catamorphism** | `Layer<A> → A` | Child summaries suffice. Bounding volumes and postorder instruction emission fit. |
| **Paramorphism** | `Layer<(Subtree, A)> → A` | A rewrite can return an original child unchanged. Borrowed trees or shared handles avoid cloning the original beside the result. |
| **Zygomorphism** | An auxiliary `Layer<B> → B` and a main `Layer<(B, A)> → A` | A cost-aware rewrite consumes each child’s estimate and rewrite. The estimate can remain independent. |
| **Histomorphism** | `Layer<Annotated<A>> → A` where each annotation retains its descendants | A recurrence can consult grandchildren. Retained history costs space and does not deduplicate shared subproblems by identity. |
| **Anamorphism / apomorphism** | `S → Layer<S>` or `S → Layer<ReuseOrSeed>` | The latter can splice a complete subtree without descending into it. |
| **Fold fusion** | A homomorphism `h` satisfies `h ∘ a = b ∘ map(h)` | Then `h ∘ fold(a) = fold(b)` on finite trees under the pure laws. A lossy conversion or different overflow behavior can invalidate the equation. |

### Defunctionalization, graph reduction and equality saturation

A deep evaluator can express pending work as continuations. **Defunctionalization** replaces a finite family of continuation closures with data. In a union evaluator, `Visit(Id)` descends, `AfterLeft { right: Id }` starts the right subtree after the left value arrives, and `Join(Value)` retains that left value until combination. A trampoline dispatches frames from a program-owned stack. Nightly `explicit_tail_calls` permits `become dispatch(frame, stack)` when the call meets ABI and cleanup restrictions. A tail transfer can replace the native call frame, while an unfinished binary operator still needs explicit pending work. Recursive ownership can still overflow the native stack during destruction. An arena of `Layer<Id>` removes that second recursion.

**Hash-consing** interns structurally equal nodes under an explicit equality. A topologically ordered DAG with a result slot per node computes each context-independent summary once. A support summary computed with a fixed query direction can use node identity alone. An evaluator that pushes rotations downward can visit the same child with two directions, so it needs context in the key or a carrier that represents the function of direction. A generation detects reuse of a slot within one arena. A brand prevents confusion between arenas.

An **e-graph** represents equivalence classes of expressions. Congruence closure merges parents with the same operator and equivalent children. An `egg::Analysis` can propagate facts that justify rewrites, such as whether a translation is finite. An `Extractor` chooses a representative under a cost function. Floating-point reassociation needs a stated arithmetic model. A tree-size objective charges twice for a shared child and can select a poor DAG.

[Recursion schemes](https://maartenfokkinga.github.io/utwente/mmf91m.pdf) · [Stack-safe Rust frames](https://docs.rs/recursion/latest/recursion/trait.MappableFrame.html) · [Explicit tail calls](https://doc.rust-lang.org/nightly/unstable-book/language-features/explicit-tail-calls.html) · [e-class analysis](https://docs.rs/egg/latest/egg/trait.Analysis.html) · [Extraction costs](https://docs.rs/egg/latest/egg/trait.CostFunction.html)

## Places, pattern usefulness and scoped elimination

A **place expression** designates storage. Field, dereference, indexing and downcast projections identify subplaces in MIR. A value expression used as a match scrutinee is evaluated into a temporary, while a place scrutinee can bind directly into existing storage. The pattern decides which projected components are borrowed, copied or moved. A wildcard leaves the corresponding place unread, while a named binding can move it. [Place and value contexts](https://doc.rust-lang.org/reference/expressions.html#place-expressions-and-value-expressions) · [Match scrutinees and binding](https://doc.rust-lang.org/reference/expressions/match-expr.html)

A decoder can eliminate a transport representation once and return views of the original storage. The payload below retains fragmented input as a first slice and a tail of slices. An inline record uses the same result with an empty tail. A recognized tombstone has its own result, separate from malformed input.

```rust
enum Record<'a> {
    Inline(&'a [u8]),
    Fragments(&'a [&'a [u8]]),
    Tombstone,
}

enum Decoded<'a> {
    Data {
        opcode: u8,
        first: &'a [u8],
        rest: &'a [&'a [u8]],
    },
    Tombstone,
}

fn decode<'a>(record: Record<'a>) -> Option<Decoded<'a>> {
    let data = |head: &'a [u8], rest: &'a [&'a [u8]]| match head {
        [opcode @ 0x80..=0xbf, first @ ..] =>
            Some(Decoded::Data { opcode: *opcode, first, rest }),
        _ => None,
    };

    match record {
        Record::Inline(bytes) => data(bytes, &[]),
        Record::Fragments(parts)
            if let Some(i) = parts.iter().position(|part| !part.is_empty()) =>
        {
            data(parts[i], &parts[i + 1..])
        }
        Record::Fragments(_) => None,
        Record::Tombstone => Some(Decoded::Tombstone),
    }
}
```

A slice rest pattern partitions the length space, and `@` names the matched projection while imposing a range or subpattern. Default binding mode becomes `ref` when a non-reference pattern descends through a shared reference. Here `opcode` has type `&u8`. Fragmentation cannot change acceptance. Leading empty fragments carry no opcode, and a fragment containing only the opcode leaves `first` empty while the tail still holds the remaining bytes. The guard searches only for the first nonempty fragment. Searching for the first *valid* opcode instead would silently discard a malformed prefix. Edition 2024 permits explicit `mut`, `ref`, `ref mut` and reference patterns only under the applicable fully explicit rules. Match-arm `if let` guards stabilized in Rust 1.95. Their bindings are available to the remaining guard conditions and the arm. A guard evaluates with shared access to the candidate and defers a by-value move until the arm commits. An or-pattern can evaluate a guard again for a later alternative. Keep state-changing operations in the arm when they must run once. [Patterns and binding modes](https://doc.rust-lang.org/reference/patterns.html#binding-modes) · [Edition 2024 binding rules](https://doc.rust-lang.org/edition-guide/rust-2024/match-ergonomics.html) · [Rust 1.95 release notes](https://github.com/rust-lang/rust/blob/1.95.0/RELEASES.md)

The compiler checks **usefulness** by asking whether a pattern adds a value outside the preceding coverage. It splits overlapping constructor ranges and slice lengths into classes that the patterns distinguish. For exhaustiveness it asks whether a wildcard would cover a missing case. A guard can reject its pattern at runtime, so coverage still needs the fallback for fragments. A downstream match on a `#[non_exhaustive]` enum also needs a fallback for future constructors. A guarded arm, an experimental `guard_patterns` subpattern and a `pattern_type!` restriction occupy separate grammar and type-system positions. [Constructor splitting and validity](https://rustc-dev-guide.rust-lang.org/pat-exhaustive-checking.html) · [Non-exhaustive types](https://doc.rust-lang.org/reference/attributes/type_system.html#the-non_exhaustive-attribute) · [Guard patterns](https://doc.rust-lang.org/nightly/unstable-book/language-features/guard-patterns.html)

A labeled block gives a local result boundary, as in `'frame: { let Some(head) = parts.first() else { break 'frame Outcome::Empty }; interpret(head) }`. The `let else` alternative diverges relative to the binding, which is available in the rest of the block. A `return` would select the enclosing function or closure as the boundary. A `try` block selects a residual boundary and finishes with a carrier constructed from its tail expression. These forms place control independently of the allocator, iterator or visitor that drives the surrounding computation. [Labeled block expressions](https://doc.rust-lang.org/reference/expressions/loop-expr.html#labelled-block-expressions) · [Let statements](https://doc.rust-lang.org/reference/statements.html#let-statements) · [Try blocks](https://doc.rust-lang.org/nightly/unstable-book/language-features/try-blocks.html)

## Type-directed dispatch

### Ad hoc polymorphism and projected outputs

Rust's binary operator model is an open relation `(Self, Rhs) ↦ Output`. A local `Affine` can implement `Mul<Point, Output = Point>`, `Mul<Vector, Output = Vector>` and `Mul<Affine, Output = Affine>` for point action, vector action and composition. The operand types select the implementation. The result type follows from that selection, so two implementations differing only in `Output` overlap. The default `Rhs = Self` fills an omitted type argument.

A generic trait can expose the same relation for arbitrary composition. The first operation's output projection supplies the second operation's input. The signature makes disagreement between those stages unrepresentable.

```rust
trait Apply<X> {
    type Output;
    fn apply(&self, x: X) -> Self::Output;
}

struct Then<F, G>(F, G);

impl<X, F, G> Apply<X> for Then<F, G>
where
    F: Apply<X>,
    G: Apply<F::Output>,
{
    type Output = <G as Apply<F::Output>>::Output;

    fn apply(&self, x: X) -> Self::Output {
        self.1.apply(self.0.apply(x))
    }
}
```

In a dictionary-passing model, the selected implementations supply the operations. rustc can monomorphize a concrete chain into direct calls. A runtime-configurable chain can use a common carrier, a finite enum of compositions or erasure at a chosen boundary. `dyn Apply<X, Output = Y>` erases implementation identity while retaining both endpoints. Erasing the intermediate type as well requires the next operation to accept the erased representation.

### Witness indices and heterogeneous products

Extracting an element from a heterogeneous product changes the remainder's type. Use nested pairs ending in `()`. A head implementation and a tail implementation selected solely by element type overlap whenever the requested type appears at the head and in the tail. Make the proof of position an input to the trait. The constructors `Here` and `There<I>` give disjoint impl heads, and the associated remainder reconstructs the untouched prefix.

```rust
struct Here;
struct There<I>(std::marker::PhantomData<I>);

trait Pluck<T, I>: Sized {
    type Rest;
    fn pluck(self) -> (T, Self::Rest);
}

impl<T, Tail> Pluck<T, Here> for (T, Tail) {
    type Rest = Tail;
    fn pluck(self) -> (T, Tail) { self }
}

impl<T, H, Tail, I> Pluck<T, There<I>> for (H, Tail)
where
    Tail: Pluck<T, I>,
{
    type Rest = (H, Tail::Rest);

    fn pluck(self) -> (T, Self::Rest) {
        let (value, rest) = self.1.pluck();
        (value, (self.0, rest))
    }
}
```

`Pluck::<u16, There<Here>>::pluck((false, (7u16, ())))` has type `(u16, (bool, ()))`. With two occurrences of `u16`, unconstrained position inference is ambiguous. That ambiguity is semantically correct. A named key or an explicit witness is required. This is the basis for **type-directed projection**, **HList sculpting**, and consumption of a heterogeneous capability set. Long products multiply trait obligations and diagnostic size. A runtime schema belongs in a different representation.

### Higher-ranked subtyping and variance of evidence

`fn(&str)` abbreviates `for<'a> fn(&'a str)`. It is a subtype of `fn(&'static str)`, even though both function-pointer types themselves satisfy `'static`. A covariant `Unique<T>` keyed by `TypeId::of::<T>()` can therefore be coerced from one key to another **without running the second constructor**. The uniqueness invariant fails. A field `PhantomData<fn(T) -> T>` makes the parameter invariant. Its function-pointer type models no owned `T`. If the abstraction also owns or can destroy a `T`, represent that relationship separately so auto traits and drop checking reflect the actual obligations.

| Form | Dispatch or storage consequence |
|---|---|
| `<D as Decode<F>>::Record` | Fully qualified associated projection. Disambiguates the implementation before selecting its member. |
| `for<'a> Fn(&'a T) -> &'a U` | A single callable must preserve the borrow relation at every caller-selected lifetime. A single outer `'a` is a weaker promise. |
| `impl Trait` in argument position | Anonymous generic parameter. Two occurrences are independent. A repeated named parameter expresses equality. |
| `Receiver<Target = T>` · `arbitrary_self_types` | Nightly method lookup can follow a custom receiver chain even when the wrapper cannot yield an ordinary dereference. Inherent method collisions become API constraints. |

[Operator projection](https://doc.rust-lang.org/std/ops/trait.Mul.html) · [Indexed plucking in Frunk](https://docs.rs/frunk/latest/frunk/hlist/trait.Plucker.html) · [TypeId variance](https://doc.rust-lang.org/std/any/struct.TypeId.html#danger-of-improper-variance) · [Arbitrary receivers](https://doc.rust-lang.org/nightly/unstable-book/language-features/arbitrary-self-types.html) · [Metadata](https://doc.rust-lang.org/nightly/std/ptr/trait.Pointee.html)

## Callable identity, unsizing and erasure

A generic function name with selected type arguments denotes a zero-sized **function item** with its own type. Early-bound lifetimes participate in the item type, while a late-bound lifetime remains universally quantified at the call. Coercion at a typed binding or at a join of compatible arms can turn distinct function items into a common `fn` pointer. A noncapturing closure can make the same conversion, while a capturing closure needs its environment. An `unsafe extern "C" fn(...)` pointer additionally fixes call safety and ABI. Function-pointer equality is unsuitable as a semantic identifier because code generation can duplicate or merge definitions. [Function item types](https://doc.rust-lang.org/reference/types/function-item.html) · [Function pointers](https://doc.rust-lang.org/std/primitive.fn.html)

```rust
struct Frame<P: ?Sized> {
    sequence: u64,
    payload: P,
}

fn erase_length<const N: usize>(frame: Box<Frame<[u8; N]>>) -> Box<Frame<[u8]>> {
    frame
}
```

The last field is the only field depending on `P`. Structural unsizing can therefore change its pointee from `[u8; N]` to `[u8]` and attach length metadata to the owning pointer. The box still owns the allocation. Unsizing forgets `N` at the type level, so a subsequent array API requires a length witness again. The same mechanism can erase a sized last field to `dyn Transform` and attach trait-object metadata. Vtable selection requires dyn compatibility and the concrete implementation. A stable supertrait upcast can change vtable metadata as well. An inline unsized tail differs from an embedded `Box<dyn Transform>`, which leaves the enclosing struct sized and stores the separate owner in its field. [Composite unsizing and trait upcasting](https://doc.rust-lang.org/reference/type-coercions.html#unsized-coercions) · [Pointee metadata](https://doc.rust-lang.org/nightly/std/ptr/trait.Pointee.html)

An erased reference has two lifetime roles. In `&'call (dyn Transform + 'env)`, `'call` is the loan of the handle's pointee and `'env` bounds borrows inside the erased concrete type. `&'call dyn Transform` normally infers the object bound from the reference. A return type `Box<dyn Transform>` outside an expression normally defaults to `'static`, even when the outer computation has a shorter borrow. Publish `Box<dyn Transform + 'env>` when a heap-owned interpreter legitimately captures borrowed state. On nightly, `CoerceUnsized` can expose custom pointer coercions, `DispatchFromDyn` governs supported receiver dispatch, and `ptr_metadata` exposes construction and decomposition APIs. Reassembling a pointer still requires metadata appropriate to its data and pointee type. [Default object lifetime bounds](https://doc.rust-lang.org/reference/lifetime-elision.html#default-trait-object-lifetimes) · [DispatchFromDyn](https://doc.rust-lang.org/nightly/std/ops/trait.DispatchFromDyn.html) · [Pointer assembly](https://doc.rust-lang.org/nightly/std/ptr/fn.from_raw_parts.html)

## Lending type families and continuation erasure

A front-coded dictionary stores `(keep_bytes, suffix)` records. Decoding `(0, "car"), (3, "t"), (2, "t")` produces `car`, `cart`, `cat` in one reusable buffer. `Iterator::Item` is fixed for an iterator type and can borrow external storage. A cursor that overwrites its own buffer needs a family of results indexed by each call's exclusive borrow. A GAT preserves that dependency and permits implementations that return mapped slices, guards or owned rows.

```rust
use std::ops::ControlFlow;

pub trait Rows {
    type Error;
    type Row<'a>: AsRef<str>
    where
        Self: 'a;

    fn next(&mut self) -> Result<Option<Self::Row<'_>>, Self::Error>;
}

pub struct FrontCoded<'src> {
    pub edits: std::slice::Iter<'src, (usize, &'src str)>,
    pub prefix: String,
}

#[derive(Debug)]
pub struct InvalidPrefix(pub usize);

impl Rows for FrontCoded<'_> {
    type Error = InvalidPrefix;
    type Row<'a> = &'a str where Self: 'a;

    fn next(&mut self) -> Result<Option<Self::Row<'_>>, Self::Error> {
        let Self { edits, prefix } = self;
        edits
            .next()
            .map(move |&(keep, suffix)| {
                prefix.get(..keep).ok_or(InvalidPrefix(keep))?;
                prefix.truncate(keep);
                prefix.push_str(suffix);
                Ok(prefix.as_str())
            })
            .transpose()
    }
}

pub trait VisitRows<B, E> {
    fn next_with(
        &mut self,
        visit: &mut dyn for<'a> FnMut(&'a str) -> ControlFlow<B>,
    ) -> Result<Option<ControlFlow<B>>, E>;
}

pub struct ByVisitor<T>(pub T);

impl<T: Rows, B> VisitRows<B, T::Error> for ByVisitor<T> {
    fn next_with(
        &mut self,
        visit: &mut dyn for<'a> FnMut(&'a str) -> ControlFlow<B>,
    ) -> Result<Option<ControlFlow<B>>, T::Error> {
        self.0.next().map(|row| row.map(|row| visit(row.as_ref())))
    }
}
```

A row lent from `prefix` keeps the exclusive borrow until its last use. `'src` describes the lifetime of compressed records. The GAT index describes the active call's scratch access. An invalid byte offset consumes the malformed edit while preserving the prior prefix. If the next record depends on that edit, the decoder can transition to a failed state or make the first error terminal in its traversal contract.

Publish `Row<'a>: AsRef<str> where Self: 'a` when every well-formed projection has that capability. A consumer-side `for<'a> R::Row<'a>: AsRef<str>` quantifies over the projection and can imply `'static` under the default solver, as observed on rustc 1.102.0-nightly even for lenders backed by local buffers. A separate conversion operation can expose the view when the family already has a weaker contract. [GAT well-formedness](https://doc.rust-lang.org/reference/items/associated-items.html#required-where-clauses-on-generic-associated-types) · [Higher-ranked projection limitation](https://blog.rust-lang.org/2022/10/28/gats-stabilization/)

`Rows` has a GAT, so it does not meet stable dyn-compatibility rules. `dyn VisitRows<Found, DecodeError>` instead fixes both answer types outside each loan. The backend still owns the concrete row and destroys it locally. The callback may return an owned `Found` or copy bytes into it. Its result type cannot depend on that call's scratch lifetime. The existential row representation has become a universal callback argument. The erased path pays for indirect calls, and the adapter newtype gives that path an explicit implementation without reserving a blanket impl over every `Rows` type. [Dyn compatibility](https://doc.rust-lang.org/reference/items/traits.html#dyn-compatibility) · [Higher-ranked trait bounds](https://doc.rust-lang.org/reference/trait-bounds.html#higher-ranked-trait-bounds)

## Generativity, variance and scoped capabilities

A partition position needs evidence of its index range and partition identity. Private construction ties the index to the immutable table. An invariant lifetime beneath a fresh higher-ranked binder prevents callers from mixing positions from separate invocations, even over the same allocation.

```rust
mod partition {
    use std::marker::PhantomData;

    type Brand<'id> = PhantomData<fn(&'id ()) -> &'id ()>;

    pub struct Partition<'data, 'id, T> {
        parts: &'data [&'data [T]],
        brand: Brand<'id>,
    }

    pub struct Slot<'id> {
        index: usize,
        brand: Brand<'id>,
    }

    pub fn scope<'data, T, R>(
        parts: &'data [&'data [T]],
        use_parts: impl for<'id> FnOnce(Partition<'data, 'id, T>) -> R,
    ) -> R {
        use_parts(Partition { parts, brand: PhantomData })
    }

    impl<'data, 'id, T> Partition<'data, 'id, T> {
        pub fn resolve(&self, index: usize) -> Option<Slot<'id>> {
            self.parts
                .get(index)
                .map(|_| Slot { index, brand: PhantomData })
        }

        pub fn take(&self, slot: Slot<'id>) -> &'data [T] {
            self.parts[slot.index]
        }
    }
}
```

The marker places `'id` contravariantly in the function input and covariantly in its output, giving invariance. A shared-borrow marker alone would allow two brands to shorten toward a common lifetime. The callback introduces the fresh placeholder inside its bound. `R` and `'data` are already outside that binder. Returning a data slice is legal through `R`, while returning a branded slot would export the placeholder. An inner partition would require a different placeholder even when it shares the table. [Subtyping and variance](https://doc.rust-lang.org/reference/subtyping.html) · [GhostCell's generative token](https://docs.rs/ghost-cell/latest/ghost_cell/ghost_cell/struct.GhostToken.html#method.new)

`Slot` is affine. `take` consumes it, and a caller can discard it or resolve a new slot at the same index. Structure-changing operations need a separate rule. A view can retain a loan that prevents reordering, or a mutable arena can attach a generation to reused indices. The brand proves origin and the generation identifies a live occupant. Within a scope, an async continuation can suspend with a brand. Returning that future as `R` still requires a result type independent of the bound brand.

## Consumer composition and algebraic algorithms

### Transducers, contravariance and internal iteration

A reducing function has shape `(S, B) → ControlFlow<E, S>`. A projection `A → Option<B>` pulls that consumer back to one over `A`, using the incoming state for a skipped item. The element type changes contravariantly and the step keeps its original state and early-exit types. A parser callback, ordered tree walk or pull iterator's `try_fold` can each drive the transformed consumer.

```rust
use std::ops::ControlFlow::{self, Break, Continue};

fn select<A, B, S, E>(
    mut project: impl FnMut(A) -> Option<B>,
    mut step: impl FnMut(S, B) -> ControlFlow<E, S>,
) -> impl FnMut(S, A) -> ControlFlow<E, S> {
    move |state, a| match project(a) {
        Some(b) => step(state, b),
        None => Continue(state),
    }
}

fn crossing(
    readings: &mut impl Iterator<Item = Option<u64>>,
    budget: u128,
) -> ControlFlow<u128, u128> {
    readings.try_fold(
        0u128,
        select(std::convert::identity, |sum: u128, delta: u64| {
            match sum + u128::from(delta) {
                next if next > budget => Break(next),
                next => Continue(next),
            }
        }),
    )
}
```

The stop value includes the crossing sample, and resumption starts at its successor. The accumulator assumes representable totals. A grouping transducer also needs a **completion operation** to emit a buffered final group. Completing at exhaustion and abandoning on a break produce different outputs. A product consumer can stop both projections on the first break or freeze the finished projection while the other continues. The latter needs per-projection completion state in its carrier.

Internal iteration gives traversal control to the producer and supplies it with a consumer step. External iteration exposes a resumable cursor. A specialized `Iterator::try_fold` can fuse stepping through adapters and preserve the first residual. Stable callers can invoke it, while an implementation of the generic method must name the nightly-gated `Try` bound.

### Semiring polymorphism in path algebras

A topological traversal can evaluate `value[v] = ⨁ (value[u] ⊗ weight[u,v])` over incoming edges. The algebra distinguishes combining alternatives from extending a path. Additive zero describes an unreachable vertex and multiplicative one describes the empty path at the source. Distributivity is what permits folding all prefixes into one summary before extending them along a common outgoing edge.

| Interpretation | Alternative ⊕ | Extension ⊗ | Zero / one |
|---|---|---|---|
| Boolean reachability | OR | AND | false / true |
| Path multiplicity | addition | multiplication | 0 / 1 |
| Tropical shortest distance | minimum | addition | +∞ / 0 |
| Max-plus critical path | maximum | addition | −∞ / 0 |
| Viterbi log score | maximum | addition of log weights | −∞ / 0 |
| Total log mass | log-sum-exp | addition of log weights | −∞ / 0 |

For min-plus over bounded integers, `Option<Cost>` can distinguish infinity from the greatest finite cost. Its derived order puts `None` **first**, so a derived `min` picks the wrong answer. Define addition of alternatives explicitly. Decide separately what overflowing a finite extension means. Counting preserves parallel edge multiplicity. Reachability is idempotent and can collapse parallel edges. Cyclic graphs need another evaluation strategy, and unrestricted path counting may diverge. The algebra changes which graph transformations are legal.

### Parallel folds and partition laws

Independent partition summaries compose when `summary(xs ++ ys) = merge(summary(xs), summary(ys))` and the empty summary is an identity. Associativity permits regrouping, commutativity permits permutation, and idempotence permits duplicate contributions. A right-biased latest-update map permits an ordered reduction tree. An unordered reduction needs update timestamps with a deterministic tie-breaker if it is to recover the same winners.

Rayon’s `Producer` divides input, `Consumer` divides the reducing work, `Folder` accumulates within a partition, and `Reducer` joins partition results. `map_init` creates state as work splits. Its cardinality is unrelated to any promise of one scratch buffer per worker. `IndexedParallelIterator` carries exact partition positions. A filtering step loses that guarantee. Exact compaction can instead count by block, prefix-scan block counts, then write each block into a disjoint range.

For reproducible floating-point reductions, a fixed partition tree fixes one rounding schedule. A mathematically associative merge can still round differently when the partitioning changes. Compensated local sums reduce error, but merging those states requires a defined algorithm. A deterministic sum across arbitrary partitions needs stronger arithmetic, such as an exact accumulator for the supported input range and a single final rounding.

[Iterator folding](https://doc.rust-lang.org/std/iter/trait.Iterator.html#method.try_fold) · [Semiring parsing](https://aclanthology.org/J99-4004/) · [Rayon plumbing](https://docs.rs/rayon/latest/rayon/iter/plumbing/index.html) · [Parallel scans](https://www.cs.cmu.edu/~guyb/papers/Ble93.pdf)

## Canonical event streams

### Ordered merge of change points

An occlusion profile stores only the change points of a piecewise-constant map over half-open intervals. The value at a coordinate is the maximum active rank, with `None` as bottom. The caller chooses an ordered rank, such as `(priority, source_id)` for deterministic identity on ties. The sweep then operates on the chosen order.

```rust
use itertools::{EitherOrBoth, Itertools};
use std::ops::Range;

pub struct Profile<R>(Vec<(i64, Option<R>)>);

impl<R: Copy + Ord> Profile<R> {
    pub fn span(range: Range<i64>, rank: R) -> Self {
        Self((!range.is_empty())
            .then(|| vec![(range.start, Some(rank)), (range.end, None)])
            .unwrap_or_default())
    }

    pub fn overlay(self, other: Self) -> Self {
        use EitherOrBoth::{Both, Left, Right};

        Self(self.0.into_iter()
            .merge_join_by(other.0, |a, b| a.0.cmp(&b.0))
            .scan([None; 2], |active, event| {
                let (x, next) = match event {
                    Left((x, a)) => (x, [a, active[1]]),
                    Right((x, b)) => (x, [active[0], b]),
                    Both((x, a), (_, b)) => (x, [a, b]),
                };
                *active = next;
                Some((x, next[0].max(next[1])))
            })
            .dedup_by_key(|&(_, rank)| rank)
            .collect())
    }

    pub fn visible<'p>(
        &'p self, viewport: &Range<i64>,
    ) -> impl Iterator<Item = (Range<i64>, R)> + use<'p, R> {
        let Range { start, end } = *viewport;
        let first = self.0.partition_point(|e| e.0 <= start).saturating_sub(1);
        let last = self.0.partition_point(|e| e.0 < end);
        self.0[first.min(last)..last.saturating_add(1).min(self.0.len())]
            .array_windows()
            .filter_map(move |[(x, rank), (y, _)]| {
                let clip = start.max(*x)..end.min(*y);
                (!clip.is_empty()).then_some((clip, (*rank)?))
            })
    }
}
```

`EitherOrBoth` distinguishes an absent event from an event that clears an operand's current rank. At a shared coordinate, `Both` applies both changes before emitting the maximum. Consecutive deduplication keeps the first knot of each constant run. Each input already summarizes its active layers, so the scanner retains one active rank per operand.

For `A = 0..8`, `B = 2..6` and `C = 6..10` with `A < B < C`, the canonical knots are `0:A, 2:B, 6:C, 10:None`. B’s end and C’s start coincide. Exposing the left event first could invent a spurious reappearance of A. The endpoint at 8 disappears. A query for `4..9` returns `4..6:B` and `6..9:C`. The predecessor knot establishes coverage at the left edge. `use<'p, R>` frees the temporary viewport immediately.

A merge costs `O(m + n)` in input knots. A left fold over singleton profiles can be quadratic. Balanced merging costs at most `O(n log n)` for `n` initial spans because a level can only retain or discard input event coordinates. Pointwise maximum forms a join-semilattice. A left-biased tie rule can preserve associativity while making operand order observable. Worker-local source numbers can change the rank itself.

The winning rank suffices for subsequent maximum overlays. Arbitrary layer deletion needs suppressed contenders, and partial transparency needs a composition law over richer values. A sorted endpoint sweep with an active multiset can retain the information needed by deletions in a flat batch.

[Itertools 0.16 · merge join](https://docs.rs/itertools/0.16.0/itertools/trait.Itertools.html#method.merge_join_by) · [Consecutive deduplication](https://docs.rs/itertools/0.16.0/itertools/trait.Itertools.html#method.dedup_by_key) · [Slice partitioning](https://doc.rust-lang.org/std/primitive.slice.html#method.partition_point) · [Precise capturing](https://doc.rust-lang.org/reference/types/impl-trait.html#precise-capturing)

## Residual composition and resumable cursors

Traversal can finish, stop on a visitor decision or fail decoding. `ControlFlow<Stop, Position>` gives the visitor stop a typed witness and records normal progress in the other case. `Result<ControlFlow<Stop, Position>, E>` adds a separate failure channel. The traversal implementation can map decoding errors and successful stops to the same internal break while exposing both decisions to its caller.

`try_fold` receives `&mut self`. It has consumed the item handed to the breaking step and leaves successors available. Put the breaking item in the residual if the next stage must reconsider it. `collect::<Result<Vec<_>, _>>()` takes its iterator by value. Lending `&mut I` retains the underlying cursor. `flatten` uses `Result::into_iter` and therefore treats an error as zero items. `transpose` preserves the distinction between failure and absence. [Iterator short-circuit contract](https://doc.rust-lang.org/std/iter/trait.Iterator.html#method.try_fold) · [Result transposition](https://doc.rust-lang.org/std/result/enum.Result.html#method.transpose)

`Try::branch` separates continuation output from the carrier’s colored residual. `Result<T, E>` exposes a residual formed as `Result<!, E>`, while `ControlFlow<B, C>` uses `ControlFlow<B, !>`. The never type `!` occupies the continuation position. In the December source, `Infallible` aliases `!`. Keeping the carrier's constructor colors the residual. A `Break(E)` and `Err(E)` still belong to separate protocols. `FromResidual` controls conversion at the enclosing boundary, including `Result` error conversion from an applicable `From` implementation. `try_trait_v2` gates direct use of the generalized protocol. Stable `?` uses it for supported standard carriers. [Try](https://doc.rust-lang.org/std/ops/trait.Try.html), [FromResidual](https://doc.rust-lang.org/std/ops/trait.FromResidual.html).

### Two short-circuit protocols in one traversal

Take an iterator of decimal byte pairs. A malformed coordinate is an error. A pair meeting a threshold is a successful stopping witness. Only the prefix through the first witness may be inspected. The implementation uses a typed `try` expression to confine parse residuals to a smaller scope than traversal residuals.

```rust
#![feature(try_blocks_heterogeneous)]

use std::num::ParseIntError;
use std::ops::ControlFlow::{self, Break, Continue};

pub fn first_crossing<'a>(
    rows: &mut impl Iterator<Item = (&'a str, &'a str)>,
    limit: i64,
) -> Result<ControlFlow<(i64, i64), usize>, ParseIntError> {
    match rows.try_fold(0usize, |count, (a, b)| {
        match try bikeshed Result<(i64, i64), ParseIntError> {
            (a.parse()?, b.parse()?)
        } {
            Ok(pair) if pair.0 < limit && limit <= pair.1 => Break(Ok(pair)),
            Ok(_) => Continue(count + 1),
            Err(e) => Break(Err(e)),
        }
    }) {
        Break(result) => result.map(Break),
        Continue(count) => Ok(Continue(count)),
    }
}
```

Inside the fold the carrier is `ControlFlow<Result<Hit, Error>, Count>`. Both stopping cases occupy `Break`, and the final match distributes the carriers into `Result<ControlFlow<Hit, Count>, Error>`. A `?` inside the fold exits the nearest residual boundary, so a local typed try block lets the closure classify the parse result before selecting its own break. `bikeshed` is the provisional grammar in this nightly. [Heterogeneous try blocks](https://github.com/rust-lang/rust/issues/149488).

## Opaque types, return bounds and async lending

A return-position opaque type has identity from its declaration and captured generic arguments. Each instantiation has one hidden type, so branches returning two distinct adapter or closure types need a common concrete representation. A return-position opaque type in a trait (RPITIT) is an anonymous associated return type chosen by each implementation. Stable generic consumers can use its declared bounds. Named associated types give them a projection for additional bounds. A hand-written future or erased pointer supplies a nameable stable implementation when a native future type cannot be named. Nightly `impl_trait_in_assoc_type` lets the associated definition itself be opaque. [Opaque types and RPITIT](https://doc.rust-lang.org/reference/types/impl-trait.html), [opaque associated type tracking](https://github.com/rust-lang/rust/issues/63063).

| Interface | Consequence |
|---|---|
| `fn run(&self) -> impl Iterator<Item = Item>` | Consumers rely on declared capabilities. An implementation can pick an adapter without exposing its path |
| `type Iter<'a>: Iterator where Self: 'a` | Generic consumers can project `T::Iter<'a>` and constrain the family where an operation needs it |
| `type Iter<'a> = impl Iterator<Item = Item> where Self: 'a` | Gated associated opaque definition. The trait names the family and the impl hides its concrete return |
| `type Saved = impl Trait` with `#[define_opaque(Saved)]` | Gated reusable opaque alias. Defining items agree on one hidden type, distinct from independent RPITs |
| `impl Trait + use<'store, T>` | Permit capture only of named parameters. Type and const generics in scope must appear, so name an APIT parameter if necessary |
| `impl Trait + 'store` | Require the hidden type to outlive `'store`. Edition 2024 capture can still include unrelated lifetime parameters |
| `Pin<Box<dyn Future<Output = R> + Send + 'a>>` | Stable erased lifetime-dependent future, with boxing and virtual polling as part of the representation |

A borrowed callback that suspends has a family of call futures. With `impl for<'a> AsyncFnMut(&'a mut [u8])`, the returned future can borrow both the argument and the callable, and the next exclusive call must wait until the earlier future releases its borrow. With `impl for<'a> FnMut(&'a mut [u8]) -> F`, `F` is chosen outside the binder. It cannot express a different future type as a function of each argument borrow. A closure returning an async block can clone a handle into an independent owned future, while an async closure can lend its captured state. `move` describes how captures enter the closure. The capture’s use determines whether an ordinary closure implements `Fn`, `FnMut`, or only `FnOnce`. Its owned references can still borrow external storage. [Async closures and call families](https://blog.rust-lang.org/2025/02/20/Rust-1.85.0/), [closure types and async lending](https://doc.rust-lang.org/reference/types/closure.html).

A receiver can be `Send` while its method future retains thread-local state. The handoff boundary needs evidence about the particular method's hidden return. Nightly **return type notation** constrains that return at the consumer without imposing a stronger contract on every `PageSource`.

```rust
#![feature(return_type_notation)]

pub trait PageSource {
    type Error;

    async fn read(&self, offset: u64) -> Result<Vec<u8>, Self::Error>;
}

pub fn handoff<S>(
    source: S,
    offset: u64,
) -> impl Future<Output = Result<Vec<u8>, S::Error>> + Send + 'static
where
    S: PageSource + Send + 'static,
    S::read(..): Send,
{
    async move { source.read(offset).await }
}
```

A runtime asking for `Future::Output: Send + 'static` additionally needs a corresponding bound on `S::Error`. The future and eventual output can have different auto traits. An async block owning a `Send` receiver can still contain the `!Send` future returned by a method. Conversely when an implementation copies a key or clones an independent handle synchronously before building the future, the future can omit the receiver borrow altogether. That is a structural reason to publish `fn read(..) -> impl Future + Send` as the stable variant of the contract. A trait that publishes the stronger return contract globally rejects local-only implementations. [Return type notation](https://github.com/rust-lang/rust/issues/109417), [Tokio spawn requirements](https://docs.rs/tokio/latest/tokio/task/fn.spawn.html).

## Suspension, drop elaboration and cancellation

A native future's initial state owns its captures before first poll. A suspended state retains its active child future and locals required after resumption or for destruction. An immutable by-reference capture can require `Sync` of its referent before poll. Dropping a handle inside the body changes subsequent states. A synchronous outer operation can transfer only the data the initial state needs.

A `!Send` guard used only in a nested block can end before the suspended state is formed. A guard bound in a match scrutinee or by an if/match temporary may survive a larger region than the last read. Borrow liveness and destructor scope are different analyses. A method call that takes `&self` can borrow the guard for a few instructions while the guard itself still needs destruction after await. Express the synchronization boundary by owning the borrowed answer in a separate block, then pass that answer into the suspendable stage. Edition 2024 narrows certain `if let` and block tail temporary scopes. An equivalent rewrite to `match` can intentionally restore the longer scrutinee lifetime. [Edition 2024 temporary scopes](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-tail-expr-scope.html), [if-let scope](https://doc.rust-lang.org/edition-guide/rust-2024/temporary-if-let-scope.html), [destructors](https://doc.rust-lang.org/reference/destructors.html).

MIR records moves and conditional initialization of projected places. Drop elaboration inserts the paths needed to destroy only the fields initialized on that execution, including cleanup along unwind edges. A user-defined `Drop` can inspect the whole value, so moving an individual field out of such a type is restricted even when it would work for a non-`Drop` struct. A transaction value can use `Option<T>::take` to hand out a resource before guard destruction because the parent remains fully initialized in an explicit empty phase. An unwind handler must tolerate any partial progress published before the guard runs. A guard destructor cannot implement a requirement that safe clients finish a transaction, since safe code can forget it. [MIR drop elaboration](https://rustc-dev-guide.rust-lang.org/mir/drop-elaboration.html), [drop check](https://doc.rust-lang.org/nomicon/dropck.html), [forget](https://doc.rust-lang.org/std/mem/fn.forget.html).

Pinning commits an address-sensitive pointee to its location until destruction. The drop guarantee also forbids reusing its storage before destruction, even when the underlying bytes can be accessed by unsafe code. Structural pin projection decides which fields inherit that contract. For a wrapper containing an active child future and a movable metadata buffer, a projection can give `Pin<&mut Child>` for polling and `&mut Buffer` for replacement. Once the child is structurally pinned, the wrapper's `Unpin` behavior and destructor must honor that projection. `Pin<Box<F>>` owns the allocation and `Pin<&mut F>` borrows pinned storage. Either handle can move while retaining the same pointee. Choosing `F = dyn Future<Output = T>` independently erases the concrete future. [Pin contract, drop guarantee and structural projection](https://doc.rust-lang.org/std/pin/#projections-and-structural-pinning)

The cancellation protocol follows ownership at the suspension point. A queue send future can own an unsent message and drop it when another branch wins a race. Await capacity separately, with the message held outside the future, when a losing branch must retain it. After the permit is obtained, transfer the message once and make the next milestone explicit. Reserving capacity can still lose its queue position when cancelled. An enqueue acknowledgement cannot establish that a worker processed the value. The same resource identity matters for middleware that polls one service instance ready and then calls a clone. Readiness can reserve capacity on the first value. Move that exact ready instance into the future, or call it before wrapping its returned future. [Tokio send and reserve](https://docs.rs/tokio/latest/tokio/sync/mpsc/struct.Sender.html), [Tower readiness and cloning](https://docs.rs/tower-service/latest/tower_service/trait.Service.html#be-careful-when-cloning-inner-services).

The unstable coroutine interfaces distinguish three channels. `Coroutine<R>::resume(Pin<&mut Self>, R)` yields `CoroutineState<Yield, Return>`, so the resume argument, intermediate yield and final result have independent types. A `gen move` block expresses a lazy producer with its own state retained over `yield`. Its iterator interface chooses a narrower observation of the coroutine. Async futures instead return `Poll::Pending` with a wakeup protocol and complete once. Experimental `AsyncIterator::poll_next` and `for await` give repeated async production, while a lending async cursor needs a result family indexed by each call's borrow. Nightly `async_fn_in_dyn_trait` experiments with erasing async methods directly. A stable boxed future commits explicitly to allocation and dynamic polling. Nightly `AsyncDrop::drop(self: Pin<&mut Self>)` experiments with suspension during destruction. A result-bearing completion operation can express recoverable close failure or caller-selected retry. [Coroutine protocol](https://doc.rust-lang.org/nightly/std/ops/trait.Coroutine.html) · [Generator blocks](https://doc.rust-lang.org/nightly/unstable-book/language-features/gen-blocks.html) · [Async iteration syntax](https://doc.rust-lang.org/nightly/unstable-book/language-features/async-for-loop.html) · [Async dyn method experiment](https://github.com/rust-lang/rust/issues/133119) · [AsyncDrop](https://doc.rust-lang.org/nightly/std/future/trait.AsyncDrop.html)

## Coherence, normalization and solver universes

In a public trait, generic parameters choose which implementation may apply, while associated types describe what follows once the implementation is selected. A type-directed plugin trait `Decode<Format>` permits a decoder to implement several formats. Its `Record` and `Error` projections can then follow each pairing. `Decode<Format, Record = T>` is the equality connecting a decoder to a transformation over `T`. A bound such as `Decode<Format, Record: Display>` instead asks whether the linked type satisfies a capability. [Associated types and bounds](https://doc.rust-lang.org/reference/items/associated-items.html#associated-types).

The **parameter environment** supplies assumptions while a generic body is checked. A projection may remain abstract even when a later monomorphization selects a concrete implementation. The next solver uses goals such as `NormalizesTo` for a normalization step and `AliasRelate` when equality depends on alias normalization. Consider a blanket impl with `type Output = u8` for all inputs. Two projections with different inputs can agree because normalization converges to the same output. Comparing projection arguments structurally would miss that equality and can miss overlap during coherence. [Normalization and alias equality](https://rustc-dev-guide.rust-lang.org/normalization.html) · [Next-solver changes](https://rustc-dev-guide.rust-lang.org/solve/significant-changes.html)

**Canonicalization** turns inference variables local to a caller into canonical variables with universe information, so a solver query can be evaluated and cached apart from that caller's inference context. A `for<'a>` goal introduces a rigid placeholder in a new universe. An outer variable cannot be solved using a name visible only inside that binder. This is the compiler operation behind the inability to export a generative brand through `R`. Well-formed reference types can supply implied outlives bounds. Recursive goal cycles have separate rules. A cyclic proof that a recursive aggregate is `Send` can use coinduction, while `type Output = <Self as Trait>::Output` supplies no base type to normalize to. [Canonicalization](https://rustc-dev-guide.rust-lang.org/solve/canonicalization.html) · [Coinduction and productive cycles](https://rustc-dev-guide.rust-lang.org/solve/coinduction.html) · [Implied bounds](https://doc.rust-lang.org/reference/trait-bounds.html#implied-bounds)

The orphan rule scans `Self` and trait arguments in order. A foreign trait with a local type late in the argument list can reject an uncovered parameter appearing before that local type. A fundamental wrapper such as `Box<Local>` can respect locality of the wrapped type, yet `Box<T>` leaves `T` uncovered. A blanket implementation of a local extension trait over all iterators rules out conflicting implementations for covered special cases. A newtype confines the behavior to an explicit adapter. A negative impl is a compatibility commitment. Absence of a positive impl can still leave another crate free to add one. Nightly `min_specialization` permits constrained forms of compiler-selected overlap. A runtime predicate remains part of the selected implementation's execution. [Coherence and orphan rules](https://doc.rust-lang.org/reference/items/implementations.html#trait-implementation-coherence), [negative impls](https://github.com/rust-lang/rust/issues/68318), [specialization](https://github.com/rust-lang/rust/issues/31844).

Stable free type aliases expand to their right-hand sides. Writing `type Owned<T: Clone> = Box<T>` does not turn the alias into a proof of `T: Clone` at its use sites. A wrapper or an operation can declare the invariant at a boundary where Rust enforces it. Nightly `checked_type_aliases` experiments with checking declaration well-formedness, enforcing bounds at alias uses and changing the privacy rules. An inherent associated type would let a family belong to its concrete receiver type, while a trait-associated family establishes projection through a selected impl. `associated_type_defaults` experiments with defaulting that projection in trait declarations. Inside a generic trait method a default that implementations can override provides weaker equality evidence than a declared bound. [Checked type aliases](https://github.com/rust-lang/rust/issues/112792) · [Inherent associated types](https://github.com/rust-lang/rust/issues/8995) · [Associated type defaults](https://github.com/rust-lang/rust/issues/29661)

### Lowering stages and the evidence they retain

| Stage | What to inspect |
|---|---|
| Macro expansion and resolution · `-Zunpretty=expanded` | Generated declarations, impl heads and expansion order. Pretty-printed text loses syntax contexts used by hygiene |
| HIR and type checking · THIR construction | Resolution, inferred types and adjustments feed typed bodies. Exhaustiveness, unsafety and explicit tail-call checking use THIR |
| MIR borrow checking · `-Zdump-mir=<filter>` | Control-flow points, projected places, loans, moves and liveness. `-Zpolonius=next` selects experimental loan reasoning |
| Trait solving · `-Znext-solver=globally` | Select the next solver for bodies as well as coherence. `-Zassumptions-on-binders` exercises higher-ranked assumptions, includes `min_coroutines` and `constraints` modes on this nightly, and implies the global solver |
| MIR transform and interpretation | Drop elaboration follows initialization state. Coroutine transformation creates state-dependent storage and drop paths. CTFE interprets MIR for required constants |
| Monomorphization · `-Zprint-mono-items` | Observe concrete reachable definitions collected for codegen. One generic source item can generate several concrete instances |
| Backend · `--emit=llvm-ir` | Observe optimized code for a concrete instantiation and target. Debug format choices, target features and LTO can change what reaches this stage |

rustc organizes these operations as queries. A red–green incremental dependency graph can reuse a result when its inputs stay green, or when recomputation produces the same fingerprint. Downstream work therefore follows query dependencies and results. A change in a public generic implementation can still require code generation in another crate that instantiates it. [Compiler overview](https://rustc-dev-guide.rust-lang.org/overview.html) · [THIR](https://rustc-dev-guide.rust-lang.org/thir.html) · [Monomorphization collection](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html) · [Red–green queries](https://rustc-dev-guide.rust-lang.org/queries/incremental-compilation.html)

`values.push(values.len())` reserves a two-phase mutable receiver loan, reads length, then activates exclusivity at the call. `Vec::push(&mut values, values.len())` creates an explicit mutable reference while evaluating the first argument and is rejected. The distinction comes from the receiver adjustment's reservation and activation. Non-lexical regions follow MIR control flow, so last use can end a borrow while the borrowed owner's destruction remains scheduled. [Two-phase borrows](https://rustc-dev-guide.rust-lang.org/borrow-check/two_phase_borrows.html) · [MIR borrow checking](https://rustc-dev-guide.rust-lang.org/borrow_check.html)

## Capture, reborrowing and data layout

### Capture modes, call traits and lifetime binders

The **capture path** is a place, possibly truncated to an ancestor. The **capture mode** determines how the environment obtains it. The **call trait** follows from what the body does with the environment. These three decisions are independent enough that a `move` closure can still implement `Fn`, and a closure with no `move` can be `FnOnce` because the body consumes a captured field.

| Spelling | Contract and edge case |
|---|---|
| `move \|x\| state.lookup(x)` | Own the captured place, possibly a reference. Repeated shared use permits `Fn`. A borrowed referent can still bound the environment’s lifetime. |
| `async move \|row\| sink.write(row).await` | Capture into an async closure. A call future may then reborrow the closure. `move \|row\| async move { … }` constructs an ordinary closure whose body transfers values into a separate future. |
| `for<'a> \|s: &'a str\| -> &'a str { s.trim() }` | `closure_lifetime_binder` places the universal binder on the literal. The explicit signature relates each returned borrow to that invocation. |
| `\|\| move(value)` | `move_expr` experiments with explicit capture of an individual value. Selecting an owned capture does not imply that repeated calls can move it out. |
| `x.use` · `use \|x\| …` | `ergonomic_clones` introduces capture behavior governed by `UseCloned`. In particular, cloning a reference-counted owner extends storage lifetime and modifies a counter. |
| `&raw const packed.field` | Construct a raw place pointer without first creating an unaligned reference. Closure precision can still truncate at the packed object. |
| `value.match { … }` · `deref!(pattern)` | `postfix_match` keeps a long producer next to its elimination. `deref_patterns` changes matching through supported smart pointers. The latter affects borrowing and movement. |

**Unique immutable capture** arises when a closure both needs shared access to a binding holding `&mut T` and mutates through it. An ordinary shared borrow of that binding would permit incompatible aliases. A mutable capture would require the binding itself to be mutable. This capture kind has no standalone type spelling. A dereference through a shared reference, a packed aggregate, indexing and an arbitrary `Deref` can change which prefix is captured. `Box` receives special treatment. Disjoint capture also changes when uncaptured siblings are dropped and which fields contribute to `Send`.

### Reborrowing and capability suppression

`SyncView<T>` is a useful inversion of the usual synchronization problem. It can be `Sync` for a `!Sync` payload because a shared view then provides no shared access to that payload. Exclusive access still reaches it. `SyncView::from_pin_mut` and `as_pin_mut` preserve the pinning relation. This solves an interface whose mutable worker field unnecessarily makes unrelated shared queries non-`Sync`. It supplies neither concurrent mutation nor permission to move a `!Send` value across threads.

- **Exclusive reborrow.** The nightly `reborrow` experiment introduces `#[derive(Reborrow)]` for eligible aggregates. A shorter exclusive reborrow disables use of the source for the overlapping lifetime. `#[derive(CoerceShared)]` with `#[coerce_shared(Target)]` describes the shared counterpart, whose target must be `Copy`. This is a loan, unlike an independently usable duplicate of an exclusive handle.
- **Size hierarchy.** In the experimental `sized_hierarchy`, `Sized: MetaSized` and `MetaSized: PointeeSized`. The first provides static size, the second a size derivable from pointer metadata, the third permits a pointee with no available size. A pointer operation that merely transports identity needs less evidence than one constructing a value or a slice.
- **Mobility and forgetting.** `move_trait` investigates `T: ?Move`. `forget_trait` explores restrictions on skipping destruction. The December library still labels parts of the latter design unsupported. Sound stable abstractions must tolerate safe forgetting and use the existing pin contract for address-sensitive values.
- **Drop checking.** A live use and a pending destructor impose different outlives requirements. `unsafe impl<#[may_dangle] T> Drop for …` under `dropck_eyepatch` weakens the requirements for an asserted unused parameter. Owned elements with drop glue can restore transitive obligations. Phantom ownership, variance and destructor access must agree.

[Capture modes](https://doc.rust-lang.org/reference/types/closure.html) · [Explicit binders](https://github.com/rust-lang/rust/issues/97362) · [Move expressions](https://github.com/rust-lang/rust/issues/155050) · [UseCloned](https://doc.rust-lang.org/nightly/std/clone/trait.UseCloned.html) · [SyncView](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/sync/sync_view.rs) · [Marker definitions](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/marker.rs) · [Drop checking](https://doc.rust-lang.org/nomicon/phantom-data.html)

## Provenance, validity, ownership and layout

Representation restrictions become contracts at the boundary between initialized values and storage. Size, alignment, validity, niche availability, calling convention and allocation ownership answer different questions.

| Representation | Consequence |
|---|---|
| `Option<NonZeroU32>` | A documented niche uses zero for absence. `MaybeUninit<NonZeroU32>` admits other memory states, so an enclosing `Option` loses the original niche guarantee |
| `#[repr(transparent)]` | An eligible wrapper has its principal field's layout and ABI. That guarantee alone does not establish the same niche for the enclosing type |
| `#[repr(C)]` | Selects the marked aggregate's C layout rules. Nested fields keep their own representations, and padding can remain uninitialized |
| `#[repr(packed)]` · `&raw const field` | A field can be unaligned. Form a raw borrow before an unaligned read, because an intermediate reference already requires alignment |
| `UnsafeCell<T>` | Shared references can reach mutable cell storage through the cell's API. Exclusive references still require exclusivity, and concurrency still requires synchronization |
| `NonNull<T>` | A non-null covariant pointer. A wrapper exposing writes through it must account for variance and borrowing in its own interface |

`UnsafeCell<T>` preserves `T`'s layout while it changes aliasing permissions and can lose an outer niche. Substituting `UnsafeCell<NonNull<T>>` for `NonNull<T>` inside a larger type is therefore a different operation from substituting at the outer boundary. `repr(C)` also does not initialize padding or stabilize a native Rust field's layout. Decode bytes into eligible values before constructing references to typed fields. [Type layout](https://doc.rust-lang.org/reference/type-layout.html) · [Option representation](https://doc.rust-lang.org/std/option/#representation) · [UnsafeCell memory layout](https://doc.rust-lang.org/std/cell/struct.UnsafeCell.html#memory-layout) · [NonNull variance](https://doc.rust-lang.org/std/ptr/struct.NonNull.html)

A pointer's address and its allocation **provenance** participate in different operations. A tagged node pointer can clear the tag with `map_addr` and preserve its provenance. Reconstructing the same number from arbitrary bytes supplies no allocation authority. Two arrays with adjacent addresses still belong to two allocations, so a pointer into one cannot justify a typed slice spanning both. When deriving disjoint references, allocation extent, alignment, initialization and overlapping use each need their own justification. A safe split from a single valid slice establishes the non-overlap through its partition of the input loan. [Strict provenance](https://doc.rust-lang.org/std/ptr/index.html#strict-provenance) · [Raw slice construction](https://doc.rust-lang.org/std/slice/fn.from_raw_parts.html) · [Undefined behavior](https://doc.rust-lang.org/reference/behavior-considered-undefined.html)

With a fallible decoder filling `Vec::spare_capacity_mut`, ownership can advance as a prefix. A successful placement initializes one `MaybeUninit<T>` slot. An unwind guard records the number of initialized slots it owns. Commitment changes the vector's length and transfers their drop obligations, while rollback drops the same prefix before releasing storage. The vector must never name an uninitialized element as live, and the guard must relinquish a committed element before any possible second destruction. `TrustedLen` has an unsafe length contract under its nightly gate. The safe `ExactSizeIterator` trait cannot provide the same evidence for unchecked writes. [Vec spare capacity](https://doc.rust-lang.org/std/vec/struct.Vec.html#method.spare_capacity_mut) · [MaybeUninit initialization invariants](https://doc.rust-lang.org/std/mem/union.MaybeUninit.html#initialization-invariant) · [TrustedLen](https://doc.rust-lang.org/nightly/std/iter/trait.TrustedLen.html)

The nightly `transmutability` experiment exposes directional evidence through `TransmuteFrom<Source, ASSUMPTIONS>`. A destination can impose stricter validity than its source even when layouts have equal size. Supplying an assumption elects which obligation the caller will uphold, such as alignment of references embedded in the value. An accepted conversion under a particular assumption is conditional evidence. It cannot be transferred to a different source type, a changed representation or differently justified reference. [TransmuteFrom](https://doc.rust-lang.org/nightly/std/mem/trait.TransmuteFrom.html) · [Assumption parameters](https://doc.rust-lang.org/nightly/std/mem/struct.Assume.html)

### Allocator identity and in-place construction

Stable Rust 1.100 supports `Vec<T, A>` with `A: Allocator`. The same transition `Vec<T, A>::into_boxed_slice` can remove the mutable length and capacity interface while carrying allocator authority into `Box<[T], A>`. The conversion can discard excess storage, so it does not establish address stability. A borrowed arena allocator can tie allocation lifetime to the owning arena without exposing that owner in each value's element type. For raw parts, preserve a fitting layout and an equivalent allocator when reconstructing ownership. `AllocatorClone` specifies when cloning an allocator preserves that equivalence. A successful `grow` or `shrink` transfers the allocation to the returned block, and an error leaves the original live. [Allocator contracts](https://doc.rust-lang.org/std/alloc/trait.Allocator.html) · [AllocatorClone](https://doc.rust-lang.org/std/alloc/trait.AllocatorClone.html) · [Boxed slice conversion](https://doc.rust-lang.org/std/vec/struct.Vec.html#method.into_boxed_slice)

For an address-sensitive record, allocation, initialization and pinning require a different order. Construct the record at its final address before installing any self-dependent relation. A crate can model the constructor as a fallible **in-place initializer**, receiving the destination place and owning cleanup of its initialized fields on failure. The Rust for Linux `PinInit<T, E>` contract composes such initializers and only exposes the pinned owner after success. Moving a fully built self-referential value into `Box::pin` would already violate its address dependency. A future can instead establish such a dependency on its first pinned poll. [Rust for Linux pinned initialization](https://rust.docs.kernel.org/pin_init/index.html) · [Pinning address-sensitive types](https://doc.rust-lang.org/std/pin/#pinning-as-a-library-contract)

At a loadable boundary, `extern "C"` selects a function ABI. Rust 2024 `unsafe extern "C"` blocks put responsibility for the declarations on their author. `#[unsafe(export_name = "...")]` selects a symbol and assumes global naming obligations independently of ABI. Values crossing the boundary need compatible representations and a defined allocation owner. `extern "C-unwind"` selects an unwinding ABI. An opaque handle with a consuming release entry point keeps allocator and destructor choices on the originating side. [External blocks](https://doc.rust-lang.org/reference/items/external-blocks.html) · [ABI attributes](https://doc.rust-lang.org/reference/abi.html) · [FFI and unwinding](https://doc.rust-lang.org/nomicon/ffi.html#ffi-and-unwinding)

## Constant evaluation, const arguments and associated equality
CTFE interprets MIR in the target's environment, including target integer widths. A `const fn` can also be called at runtime. An inline `const { … }` block can refer to enclosing generic parameters, while a nested const item has its own item scope. Promotion can provide static storage for eligible borrowed expressions. A `const` value substituted at each use has no unique address contract. A `static` has allocation identity, including a static declared within a generic item. [Constant evaluation](https://doc.rust-lang.org/reference/const_eval.html) · [Const blocks](https://doc.rust-lang.org/reference/expressions/block-expr.html#const-blocks) · [Statics and generic scopes](https://doc.rust-lang.org/reference/items/static-items.html#statics--generics)

rustc uses different constant representations for codegen and type checking. A MIR `ConstValue` can represent data emitted through an interpreted allocation. A type-level **valtree** uses canonical leaves and branching determined by the type, allowing the solver to compare structural values. An address or active union field cannot be inferred from that tree. The fact that a body can be evaluated at compile time therefore establishes neither eligibility as a const parameter type nor symbolic equality of generic arguments. [MIR constants and valtrees](https://rustc-dev-guide.rust-lang.org/mir/index.html#representing-constants) · [CTFE entry points](https://rustc-dev-guide.rust-lang.org/const-eval.html)

### Deriving a fixed result and a runtime decoder from one layout

A packed graphics word's field sequence determines width, signedness, position and decoded cardinality. Store each field's width and signedness together in wire order. The decoder derives offsets by prefix sum and the static API derives its array length from that same sequence. This removes the independent offset table, array-length constants and per-layout decoding bodies. The layout's order and signedness stay explicit because they encode different formats.

```rust
#![feature(min_adt_const_params, generic_const_items, gca_min_const_items, gca_const_items)]

use core::gca;
use core::marker::ConstParamTy;

#[derive(Clone, Copy, PartialEq, Eq, ConstParamTy)]
pub enum Layout {
    Normal,
    Motion,
}

#[derive(Clone, Copy)]
enum Field {
    Signed(u32),
    Unsigned(u32),
}

pub enum Value {
    Signed(i32),
    Unsigned(u32),
}

impl Layout {
    const fn fields(self) -> &'static [Field] {
        use Field::{Signed, Unsigned};

        match self {
            Self::Normal => &[Signed(10), Signed(10), Signed(10), Unsigned(2)],
            Self::Motion => &[Signed(12), Signed(12), Unsigned(8)],
        }
    }
}

const FIELD_COUNT<const L: Layout>: usize = L.fields().len();

pub fn decode(word: u32, layout: Layout) -> impl Iterator<Item = Value> {
    layout.fields().iter().copied().scan(0, move |offset, field| {
        let width = match field {
            Field::Signed(width) | Field::Unsigned(width) => width,
        };
        *offset += width;
        let aligned = word << (u32::BITS - *offset);
        let shift = u32::BITS - width;
        Some(match field {
            Field::Signed(_) => Value::Signed((aligned as i32) >> shift),
            Field::Unsigned(_) => Value::Unsigned(aligned >> shift),
        })
    })
}

pub fn decode_fixed<const L: Layout>(word: u32) -> [Value; gca!(FIELD_COUNT::<L>)] {
    let mut values = decode(word, L);
    core::array::from_fn(|_| values.next().unwrap())
}
```

The layout relation emits one value per field, with positive widths and a total of 32 bits. The prefix offset positions each field's most significant bit at bit 31, so arithmetic right shift sign-extends signed fields. In `decode_fixed`, each array position consumes one yielded field. The count is the length of the sequence used by the iterator. A future rule that filters fields would invalidate that relation and require changing the definition that determines output cardinality. The runtime entry point selects a layout per word and returns the same iterator type for both layouts. The fixed entry point gives `Normal` and `Motion` different array return types. A runtime match can preserve them in an enum or erase their lengths at the boundary.

The fixed entry point uses `-Znext-solver=globally` on the December nightly. The const item body computes the count, and the argument `gca!(FIELD_COUNT::<L>)` supplies the symbolic name to the type system. Instantiation can let the backend inline the one selected field table and unroll the decoder. Reachable layout instantiations can each generate code. Keep the value-level `decode` entry for cases that share one implementation or choose a new layout per word. Further const parameters multiply the possible instances even when only one parameter changes the result type. [Structural const parameter tracking](https://github.com/rust-lang/rust/issues/154042) · [Generic const arguments](https://blog.rust-lang.org/inside-rust/2026/10/02/generic-const-args-and-you/) · [Mono-item collection](https://rustc-dev-guide.rust-lang.org/backend/monomorph.html)

`ConstParamTy` and `min_adt_const_params` govern eligibility of an ADT as a parameter. In December the fields must be at least as visible as their struct, so a structurally admissible public type cannot hide a field through that derive. A closed policy enum can encode admissible combinations as variants, or a private const parameter can stay behind a public operation. Constructing an eligible ADT with a generic constituent such as `gca!(Window { width: N, overlap: true })` requires `gca_adts` in addition to the minimal const-argument gates. The symbolic expression subset accepts eligible constructors and paths. Put arithmetic such as `N + 1` in a const item's body under `gca_const_items`. Two opaque const item bodies can fail to unify before concrete evaluation even when they later produce the same number. Defining a transparent item with a `gca!` right-hand side instead exposes its symbolic term. [Generic ADT arguments](https://github.com/rust-lang/rust/issues/163420) · [Const generics project design](https://blog.rust-lang.org/inside-rust/2026/10/02/generic-const-args-and-you/)

Associated const equality combines structural staging with dynamic dispatch. The example uses `-Znext-solver=globally` and the two declared gates on the December nightly.

```rust
#![feature(gca_min_const_items, gca_const_items)]

use core::gca;

pub trait Tile {
    const WIDTH: usize;

    fn bytes(&self) -> [u8; gca!(Self::WIDTH)];
}

pub fn erase<const WIDTH: usize>(
    tile: &impl Tile<WIDTH = { WIDTH }>,
) -> &dyn Tile<WIDTH = { WIDTH }> {
    tile
}
```

Object construction fixes the width, so an indirect call still has a concrete array return shape. The implementation behavior remains erased. Turning `WIDTH` into a runtime scalar would affect result representation as well as dispatch. Stable Rust can move width to the trait parameter `Tile<const WIDTH: usize>` and write a dyn-compatible `fn bytes(&self) -> [u8; WIDTH]`. That expands the conceptual impl space because a single concrete type can now implement a family of `Tile<WIDTH>` relations. Associated const equality preserves the “width follows the implementation” relationship. `gca_const_items` is incomplete and combines with `gca_min_const_items` on these snapshots. [Associated const equality and full const item experiment](https://github.com/rust-lang/rust/issues/151972), [minimal const item experiment](https://github.com/rust-lang/rust/issues/132980).

| Stage | Mechanism | Boundary |
|---|---|---|
| Eligible structural parameter | `min_adt_const_params`, `ConstParamTy` | Controls the parameter type independently of which generic expressions may construct it |
| Symbolic constructor | `gca_adts` with `gca!(Ctor { field: N })` | Structural matching can reason about the constructor and its symbolic arguments |
| Transparent const item | `gca_min_const_items`, optionally `generic_const_items` for a templated free item | Define the right-hand side with `gca!(...)` and refer to a symbolic value |
| Opaque const item | `gca_const_items`, `gca_min_const_items`, next solver | Full const body evaluation can depend on instantiation and introduce post-monomorphization errors |
| Macroless spelling | `gca_macroless_args` and `gca_macroless_items` | Separate experiments in implicit insertion. They do not add arithmetic to the symbolic grammar |
| Alternate incomplete implementation | `generic_const_exprs` | Uses different machinery and well-formedness obligations for expressions such as `[T; N + 1]` |
| Const-capable trait call | `const_trait_impl` · `impl const Trait for T` · `[const] Trait` | Conditional constness constrains calls during CTFE independently of equality of const arguments |
| Const propagation | `const_try` | Permission to use `?` in eligible const contexts still requires the referenced operations to support const evaluation |

## Field views, field witnesses and refinement

A method taking `&self` declares a shared borrow of the whole receiver. A closure can infer disjoint capture from the paths it uses. A stable function boundary can instead accept a borrowed field or a product of selected references so its caller retains access to siblings. The nightly `view_types` experiment represents a field subset of the original place directly.

```rust
#![feature(view_types)]

use std::view::{view_projection, view_type};

pub struct Frame {
    bytes: Vec<u8>,
    pub scratch: String,
}

type Bytes = view_type!(Frame.{ bytes });

pub fn input(frame: &Frame) -> &Bytes {
    &view_projection!(frame.{ bytes })
}
```

The lone projected reference compiles on `f80689d74`. Directly reading `input.bytes.len()` through `&Bytes` can fail during optimized MIR validation. Passing both `&view_projection!(frame.{ bytes })` and `&mut frame.scratch` to one call can reach an internal compiler error during place-conflict analysis. A projected type and accepted disjoint borrowing are therefore separate implementation milestones. November requires `view_type_macro` alongside `view_types` for the type macro. December exposes both wrappers under `view_types`. [November field-view source](https://github.com/rust-lang/rust/blob/3ef0c22cdb86ac42dc6b8f0f1ec36857daa6f2a1/library/core/src/view.rs) · [December field-view source](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/view.rs) · [View type tracking](https://github.com/rust-lang/rust/issues/155938)

The separate `field_projections` experiment makes a field a type-level witness as in `std::field::field_of!(Frame, bytes)`. An operation generic over `F: Field<Base = Frame>` can project `F::Type` and `F::OFFSET` from the same field identity. This can express a field-directed operation or lens family while retaining the base type. Forming a reference additionally needs alignment, valid storage and permission to borrow the projection. An offset computed for one layout is unsuitable as a persistent wire field identifier. [Field witnesses and supported grammar](https://doc.rust-lang.org/nightly/std/field/macro.field_of.html) · [Field trait](https://doc.rust-lang.org/nightly/std/field/trait.Field.html) · [Field projection tracking](https://github.com/rust-lang/rust/issues/145383)

`type Register = std::pat::pattern_type!(u8 is 0..=31);` describes an experimental restricted scalar type. In December, `accepted @ 0..=31` in a match over ordinary `u8` still binds `accepted` as `u8`. The range guides elimination and does not refine the binding into `Register`. November uses `pattern_type_macro` with `pattern_types`. December places the wrapper under `pattern_types` itself, and `generic_pattern_types` explores bounds that are generic constants. [Pattern type implementation](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/pat.rs) · [Pattern type tracking](https://github.com/rust-lang/rust/issues/123646) · [Generic pattern types](https://doc.rust-lang.org/nightly/unstable-book/language-features/generic-pattern-types.html)

### Construction authority and type-changing updates

| Form | Structural consequence |
|---|---|
| [`pub mut(self) field: T`](https://github.com/rust-lang/rust/issues/105077) | `mut_restriction` separates public reading from direct mutation. Interior mutability in the field type still supplies its own operations |
| [`pub impl(crate) trait T`](https://github.com/rust-lang/rust/issues/105077) | `impl_restriction` makes a trait bound public while reserving implementation authority |
| [`Stage { output: transform(input), ..stage }`](https://github.com/rust-lang/rust/issues/86555) | `type_changing_struct_update` preserves omitted fields with compatible types across a transition and requires explicit values for changed fields |
| [`Setting { required, .. }`](https://github.com/rust-lang/rust/issues/132162) | `default_field_values` fills omitted fields from their declared const defaults independently of `Default` |
| [`unsafe` fields](https://rust-lang.github.io/rfcs/3458-unsafe-fields.html) | `unsafe_fields` makes selected field operations carry an unsafe obligation for an aggregate invariant |
| [`reuse`](https://github.com/rust-lang/rust/issues/118212) | `fn_delegation` forwards implementation. Receiver adaptations still have to preserve the delegate's resource and lifetime contracts |

A typestate transition can store a stable owner beside a phase-specific field, such as `Stage<Raw>` becoming `Stage<Decoded>`. A consuming transition builds the new phase value and moves the unchanged owner. A fallible transition can instead return the previous stage with the error if failure leaves its contract intact. If the transition consumes part of the input, the residual needs a phase that represents that state. A type-changing update can express a successful reconstruction compactly under its nightly gate. A structured enum remains appropriate when a runtime caller must store a value that can be in more than one phase.

## Attribute grammars and reflection

### Declarative attributes and expansion order

An `attr` rule has one matcher for attribute arguments and another for the annotated declaration. Its expansion replaces that declaration. A `derive()` rule appends items alongside it. A field-visibility transformation belongs to the attribute form, while a new trait implementation can be a derive.

```rust
#![feature(macro_attr)]

macro_rules! specialize {
    attr($($name:ident = $n:literal),+ $(,)?)
    ($vis:vis fn $kernel:ident<const $lanes:ident: usize>($x:ident: $ty:ty)
        -> $out:ty $body:block) => {
        $vis fn $kernel<const $lanes: usize>($x: $ty) -> $out $body
        $(
            $vis fn $name($x: $ty) -> $out {
                $kernel::<$n>($x)
            }
        )+
    };
}

#[specialize(narrow = 4, wide = 16)]
pub fn correlation<const N: usize>(terms: &[(i16, i16)]) -> i128 {
    let product = |(x, y): (i16, i16)| i128::from(x) * i128::from(y);
    let (blocks, tail) = terms.as_chunks::<N>();
    blocks
        .iter()
        .map(|block| block.map(product).into_iter().sum::<i128>())
        .chain(tail.iter().copied().map(product))
        .sum()
}
```

The rule exports distinct function items from one generic body. The wrappers share a signature independent of `N`, so a runtime selector can coerce either wrapper to one function pointer type. If `$ty` or `$out` mentions `N`, the matcher still accepts it and the wrapper re-emits it outside its binder. Likewise a matched literal can be zero, which fails the chunking contract. Syntactic acceptance, type checking and code generation are separate stages. The lane count influences unrolling opportunities and the exact accumulator preserves the result across widths.

| Mechanism | Expansion boundary |
|---|---|
| `$e:expr` · `$p:pat_param` | Fragment parsing follows the macro definition’s edition. A forwarded expression is opaque to literal rematching. `tt`, `ident` and `lifetime` have special forwarding rules. |
| `$crate` · mixed-site hygiene | Resolve helpers in the defining crate independently of downstream naming. Visibility still applies. |
| `macro_metavar_expr` · `${count($x)}` · `${index()}` | Compute repetition metadata during expansion. Depth determines which sequence is counted or indexed. |
| `macro_metavar_expr_concat` · `${concat(get_, $field)}` | Synthesize an identifier in the expansion. The resulting item is subject to ordinary namespace and coherence rules. |
| `macro_derive` · `derive() (struct $n:ident $fields:tt)` | The rule covers a specific declaration grammar. Generics, where clauses and tuple forms need additional patterns or a richer parser. |
| `#[proc_macro_attribute]` · `#[proc_macro_derive(Name, attributes(...))]` | Procedural macros can parse rich syntax. Trait selection and type inference occur later. Derive helper attributes supply inert metadata to the derive. |
| `#[diagnostic::on_unimplemented]` · `#[diagnostic::do_not_recommend]` | Explain a failed obligation or omit a misleading impl suggestion while keeping the actual solver result |
| `#[track_caller]` | Propagate caller location in the direct call path. A function-pointer coercion uses a shim and loses that caller propagation |
| `#[define_opaque(...)]` | Designate a defining use of an opaque alias. Separate opaque declarations retain separate type identities |

`cfg_select!` emits the first matching token branch during expansion. `#[cfg]` can elide an item and `#[cfg_attr]` can introduce attributes. `cfg!(predicate)` produces a Boolean expression, so both arms of an ordinary `if` still face resolution and type checking. Macro expansion precedes trait solving, while CTFE reflection queries run later on selected types. The phase determines whether a mechanism can introduce declarations, inspect layouts or select over inferred evidence. [Conditional compilation](https://doc.rust-lang.org/reference/conditional-compilation.html) · [cfg_select!](https://doc.rust-lang.org/std/macro.cfg_select.html) · [Attribute safety and expansion order](https://doc.rust-lang.org/reference/attributes.html)

### Compile-time reflection and member identity

On `nightly-2026-12-19`, `TypeId::info` returns the non-exhaustive `TypeKind`. Reflection queries such as `field` and `get_impl_fn_ty` are compile-time operations. Resolve an inherent function item and coerce it to a **typed function pointer** during constant evaluation.

```rust
#![feature(type_info)]

use std::any::TypeId;

struct Codec;

impl Codec {
    fn width(word: u32) -> u32 {
        u32::BITS - word.leading_zeros()
    }
}

const WIDTH: Option<fn(u32) -> u32> = match TypeId::of::<Codec>().get_impl_fn_ty("width") {
    Some(item) => item.fn_def_to_fn_ptr::<fn(u32) -> u32>(),
    None => None,
};
```

A direct `Codec::width` path resolves by compiler-checked name. A metadata-driven registry can instead query an inherent member by name, making a rename observable as absence. The December lookup covers supported non-generic inherent items and checks compatibility with the requested pointer type. November's `TypeId::info` returned `Type`. December returns `TypeKind`, independently of stable `Any` downcasting.

- **Schema and layout.** `variants()`, `variant(i)`, `fields(i)` and `field(i, j)` traverse metadata. `FieldId::offset` describes a concrete layout. Serialization order, ABI stability and initialization of bytes do not follow from it.
- **Reflected attributes.** `#![register_tool(schema(reflect))]` with `register_tool` and `type_info` opts a tool namespace into `reflected_attrs()`. Raw documentation is available through `docs()`. An attribute string still needs interpretation.
- **Trait evidence.** `const { TypeId::of::<T>().trait_info_of::<dyn Trait>() }` requests implementation metadata for a sized source and a supported object type. Vtable metadata supplies neither valid data nor a borrow. Experimental `core::mem::type_info::of` can produce identities without the ordinary `'static` precondition. Feeding those identities into a registry whose soundness depends on that precondition is invalid.

[Attribute grammar · RFC 3697](https://rust-lang.github.io/rfcs/3697-declarative-attribute-macros.html) · [Derive grammar · RFC 3698](https://rust-lang.github.io/rfcs/3698-declarative-derive-macros.html) · [Matcher hygiene](https://doc.rust-lang.org/reference/macros-by-example.html) · [Concatenation](https://doc.rust-lang.org/nightly/unstable-book/language-features/macro-metavar-expr-concat.html) · [Reflection implementation](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/mem/type_info.rs) · [Trait metadata](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/any.rs#L773-L824)

## Kernel selection and lowering

### Shape-preserving APIs and explicit numeric policy

| Operation | Information retained |
|---|---|
| `xs.as_chunks::<N>()` · `array_windows::<N>()` | Disjoint arrays and remainder versus overlapping borrowed arrays. Both preserve the width at the type level. `N = 0` panics. |
| `slice.get_disjoint_mut([i, j, k])` | Establish bounds and non-overlap together and carry the result as an array of exclusive references. Its pairwise overlap cost matters for large batches. |
| `slice.select_nth_unstable_by` · `partition_point` | Selection partitions an unsorted slice without sorting either side. Binary partition search needs an already partitioned predicate. Equal keys require a tie policy if identity matters. |
| `Vec::extract_if(range, pred)` | Returns removed elements lazily. Dropping the iterator early retains unvisited elements. Its predicate can mutate items even when it keeps them. |
| `NonNull::try_cast_aligned::<U>` · `cast_slice(n)` | The cast establishes alignment. Slice metadata supplies an element count. Allocation extent, initialization and aliasing still need evidence. December source marks both for Rust 1.101. |
| `Alignment::new(n)` · `Alignment::of_val(x)` | Carry a nonzero power of two. The latter handles dynamically sized values. December source marks the core API for Rust 1.103. |
| `checked_cast::<D>` · `strict_cast::<D>` | `integer_casts` selects failure by `Option` or a guaranteed panic when the value cannot be represented. `wrapping_cast` and `saturating_cast` deliberately change out-of-range values. |
| `widen::<D>` · `checked_truncate::<D>` | `integer_widen_truncate` encodes the permitted width relation in the trait bound. Selection of a wider destination is a different obligation from checking a particular input. |
| `DropGuard::new(value, cleanup)` · `DropGuard::dismiss(g)` | Stable in Rust 1.100. Dismissal returns the inner value and drops closure captures without invoking cleanup. Expose an explicit completion result when cleanup can fail. |

### Automatic differentiation and activity analysis

The `autodiff` attributes synthesize derivative entry points from primal functions. `#[autodiff_forward(df, Dual, Const, Dual)]` on a two-scalar function propagates a tangent for its first input while holding the second fixed. `#[autodiff_reverse(df, Active, Active)]` on a scalar-to-scalar function takes an output adjoint seed and propagates it backward. A mutable aggregate can require **shadow storage** with `Duplicated` activity. Aliasing between primal and shadow buffers changes the computation.

Forward mode computes a **Jacobian–vector product**. Reverse mode computes a **vector–Jacobian product** and may need values saved or recomputed from the forward pass. Choosing a mode follows the number of independent seed directions and the memory budget. Generating a derivative does not define a mathematical derivative at a branch discontinuity. The attributes require an Enzyme-enabled toolchain and `-Zautodiff=Enable`. The standard-library docs specify fat LTO for the current implementation and exclude functions accepting `dyn Trait`. `PrintTA` and `PrintAA` expose type and activity analysis.

### Call sites, branch topology and CPU features

| Form | What changes |
|---|---|
| `#[target_feature(enable = "avx2")]` | The annotated function may emit those instructions. A runtime-dispatched path must establish CPU support before entering it. Dispatch once per buffer, with a portable fallback. |
| `#[cfg(target_feature = "avx2")]` | Compile-time configuration follows the crate target, independently of the feature set of an annotated function |
| [`std::simd`](https://github.com/rust-lang/rust/issues/86656) · `portable_simd` | Lane and mask operations are target-independent. Alignment, tail handling, FP semantics and instruction selection remain separate obligations |
| `-C target-cpu=…` · `-C target-feature=+…` | Change code generation assumptions across the compilation unit. A generic dispatch fallback cannot repair unsupported instructions already introduced elsewhere. |
| `#[loop_match]` · `#[const_continue]` | The `loop_match` experiment permits a known successor in a matching state loop to jump directly to its target arm. This can remove repeated indirect dispatch while retaining state-machine semantics. |
| `#[cold]` · `#[inline(never)]` | Separate execution-frequency information from an inlining request. Cold error construction can be kept out of many generic instances by factoring it into a non-generic operation. |
| `-C lto=thin` · `-C codegen-units=…` | Cross-unit optimization and partitioning affect inlining visibility, duplicate specializations and build time. Neither supplies an API-level guarantee of fusion. |
| `-Zfmt-debug=none` | Changes the observable formatting of derived debug output. It is a behavioral choice for code-size experiments and can erase useful error detail. |

[Slice operations](https://doc.rust-lang.org/nightly/std/primitive.slice.html) · [NonNull](https://doc.rust-lang.org/nightly/std/ptr/struct.NonNull.html) · [Alignment](https://doc.rust-lang.org/nightly/std/mem/struct.Alignment.html) · [Integer policy definitions](https://github.com/rust-lang/rust/blob/f80689d74e29de2854c17080202a458e0a690646/library/core/src/num/uint_macros.rs#L4306-L4440) · [Autodiff](https://doc.rust-lang.org/nightly/std/autodiff/index.html) · [Compiler options](https://doc.rust-lang.org/nightly/unstable-book/compiler-flags/autodiff.html) · [Target features](https://doc.rust-lang.org/reference/attributes/codegen.html) · [Loop dispatch](https://doc.rust-lang.org/nightly/unstable-book/language-features/loop-match.html) · [Debug formatting](https://doc.rust-lang.org/nightly/unstable-book/compiler-flags/fmt-debug.html)

## Cardinality, residuals and library release boundaries

| API | Preserved distinction |
|---|---|
| [`[T; N]::try_map`](https://github.com/rust-lang/rust/issues/79711) · `array_try_map` | Success retains `N` outputs. Failure stops construction partway and disposes of the initialized prefix |
| [`Iterator::next_chunk`](https://github.com/rust-lang/rust/issues/98326) · `iter_next_chunk` | A successful group is an owned array. On shortage the error owns the consumed partial group |
| [`Iterator::map_windows`](https://github.com/rust-lang/rust/issues/87155) · `iter_map_windows` | Calls a consumer on transient overlapping windows from an arbitrary iterator. Stable slice `array_windows` borrows windows from contiguous source storage |
| [`Iterator::try_collect`](https://github.com/rust-lang/rust/issues/94047) · `iterator_try_collect` | Changes the successful collection while preserving the residual protocol and cursor. The failing item has already been consumed |
| [`Iterator::try_reduce`](https://github.com/rust-lang/rust/issues/87053) · `iterator_try_reduce` | An unseeded reduction distinguishes normal exhaustion without an item, normal reduction and short-circuiting |
| [`OnceLock::get_or_try_init`](https://doc.rust-lang.org/nightly/std/sync/struct.OnceLock.html#method.get_or_try_init) · `once_cell_try` | Failure leaves the cell uninitialized, so a retry can re-execute any external effect performed by its initializer |
| [`Result::is_ok_or` and `is_err_or`](https://github.com/rust-lang/rust/issues/166740) · `is_ok_err_or` | The first accepts every success and delegates acceptance of errors to a predicate. The second reverses the roles |
| [`Vec::repeat` and `repeat_in`](https://github.com/rust-lang/rust/issues/164215) · `vec_repeat` | Repeat one value into owned elements, with explicit allocator selection in the second form |
| [`u32::from_ascii_bytes` and `from_ascii_bytes_radix`](https://doc.rust-lang.org/nightly/std/primitive.u32.html#method.from_ascii_bytes) | The December source marks runtime calls for Rust 1.103 after `int_from_ascii`, with separate const gating |

The language team's variadic generics discussions explore where tuple packs can be bound, expanded and constrained. They remain design work at this baseline. Fixed-arity tuple implementations generated by repetition and recursive products with index witnesses express different stable choices. Arity generation preserves flat tuple layout and needs an implementation per arity. Recursive products can induct over length through trait selection and choose nested storage. A stabilization of C variadic definitions would govern a separate ABI and argument protocol. [Variadic generics design notes](https://github.com/rust-lang/lang-team/blob/main/src/design_notes/variadic_generics.md) · [October 2026 use-case survey](https://blog.rust-lang.org/inside-rust/2026/10/27/variadic-generics-micro-survey-results/) · [C variadic RFC](https://rust-lang.github.io/rfcs/2137-variadic.html)
