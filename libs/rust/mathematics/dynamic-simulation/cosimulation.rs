use core::iter;
use core::ops::ControlFlow;
use core::sync::atomic::{AtomicBool, Ordering};
use std::collections::HashMap;
use std::io::Seek as _;
use std::path::{Path, PathBuf};
use std::thread;

use enum_map::{Enum, EnumMap};
use fmi::fmi2::import::Fmi2Import;
use fmi::fmi2::instance::{CoSimulation as _, Common};
use fmi::fmi2::schema::{ScalarVariableElement, SimpleTypeElement};
use fmi::fmi2::{self, Fmi2Error, Fmi2Res};
use fmi::fmi3::import::Fmi3Import;
use fmi::fmi3::schema::{ArrayableVariableTrait, FloatVariableAlias, InitializableVariableTrait as _, TypeDefinition, TypedVariableTrait as _, Variable, VariableAlias};
use fmi::fmi3::{self, CoSimulation as _, Fmi3Error, Fmi3Model as _, GetSet};
use fmi::import;
use fmi::traits::{FmiImport, FmiInstance, FmiStatus};
use fmi_schema::traits::{DefaultExperiment, FmiModelDescription as _};
use fs_err::File;
use itertools::{Either, Itertools as _, izip};
use nonempty_collections::NEVec;
use uom::si::f64::Time;
use uom::si::time::second;

use crate::ports::{BaseUnit, Causality, Kind, Port};
use crate::{DynamicsError, Grid};

// --- [TYPES] ---------------------------------------------------------------------------

macro_rules! typed {
    ($name:ident($instance:ty, $access:ident) $($kind:ident $variant:ident($member:ident: $native:ty)),+ $(,)?) => {
        #[derive(Clone, Copy, enum_map::Enum)]
        enum $name { $($variant,)+ }

        impl Scalar for $name {
            type Batch = ${concat($name, Batch)};

            fn batch(self, references: Vec<u32>, positions: Vec<usize>) -> Self::Batch {
                match self { $(Self::$variant => ${concat($name, Batch)}::$variant(Batch::new(references, positions)),)+ }
            }
        }

        enum ${concat($name, Batch)} { $($variant(Batch<$native>),)+ }

        impl ${concat($name, Batch)} {
            fn store(&self, instance: &mut $instance) -> Result<(), DynamicsError> {
                match self {
                    $(Self::$variant(batch) => $access::${concat(set_, $member)}(instance, &batch.references, &batch.values).map(drop).map_err(failure(Operation::Set)),)+
                }
            }

            fn gather(&mut self, input: &[f64]) -> Result<(), DynamicsError> {
                match self { $(Self::$variant(batch) => batch.gather(input, typed!($kind $native)),)+ }
            }

            fn fetch(&mut self, instance: &mut $instance, output: &mut [f64]) -> Result<(), DynamicsError> {
                match self { $(Self::$variant(batch) => batch.fetch(instance, output, $access::${concat(get_, $member)}),)+ }
            }
        }
    };
    (float $native:ty) => { |value: f64| {
        let narrowed = value.cast::<$native>();
        (narrowed.is_finite() || !value.is_finite()).then_some(narrowed)
    } };
    (integer $native:ty) => { |value: f64| value.round().to_int_checked::<$native>() };
    (boolean $native:ty) => { |value| Some(<$native>::from(value != 0.0)) };
}

macro_rules! fmi3 {
    (
        float { $($float:ident($float_name:ident: $float_type:ty)),+ $(,)? }
        integer { $($integer:ident($integer_name:ident: $integer_type:ty)),+ $(,)? }
        boolean { $($boolean:ident($boolean_name:ident: $boolean_type:ty)),+ $(,)? }
    ) => {
        typed! {
            Fmi3Type(fmi3::instance::InstanceCS, GetSet)
            $(float $float($float_name: $float_type),)+
            $(integer $integer($integer_name: $integer_type),)+
            $(boolean $boolean($boolean_name: $boolean_type),)+
        }

        impl Fmi3Type {
            fn described(definition: &TypeDefinition) -> Option<(&str, Option<&str>, Option<bool>)> {
                match definition {
                    $(TypeDefinition::$float(attributes) => Some((attributes.name.as_str(), attributes.unit.as_deref(), attributes.relative_quantity)),)+
                    _ => None,
                }
            }

            fn decoded(variable: &Variable, real: impl Fn(Option<&str>) -> Kind) -> Option<(&dyn ArrayableVariableTrait, Self, Kind, impl Iterator<Item = &str>, Option<f64>)> {
                let float_name: fn(&FloatVariableAlias) -> &str = |alias| &alias.name;
                let other_name: fn(&VariableAlias) -> &str = |alias| &alias.name;
                match variable {
                    $(Variable::$float(held) => Some((held, Self::$float, real(held.declared_type()), Either::Left(held.aliases.iter().map(float_name)), first(held.start()))),)+
                    $(Variable::$integer(held) => Some((held, Self::$integer, Kind::Integer, Either::Right(held.aliases.iter().map(other_name)), first(held.start()))),)+
                    $(Variable::$boolean(held) => Some((held, Self::$boolean, Kind::Boolean, Either::Right(held.aliases.iter().map(other_name)), first(held.start()))),)+
                    _ => None,
                }
            }
        }
    };
}

macro_rules! versioned {
    ($held:expr, $($field:ident),+ => $body:expr) => {
        match $held {
            Instance::Fmi2 { $($field,)+ .. } => $body,
            Instance::Fmi3 { $($field,)+ .. } => $body,
        }
    };
}

macro_rules! units {
    ($description:ident, $types:ident, $attributes:expr) => {{
        let bases = $description.unit_definitions.iter().flat_map(|definitions| &definitions.units).filter_map(|unit| Some((unit.name.as_str(), unit.base_unit.as_ref()?))).collect::<HashMap<_, _>>();
        $description
            .type_definitions
            .iter()
            .flat_map(|definitions| &definitions.$types)
            .filter_map($attributes)
            .filter_map(|(name, unit, relative_quantity)| {
                let base = bases.get(unit?)?;
                Some((name, BaseUnit {
                    exponents: [base.kg, base.m, base.s, base.a, base.k, base.mol, base.cd, base.rad].map(Option::unwrap_or_default),
                    factor: base.factor.unwrap_or(1.0),
                    offset: base.offset.filter(|_| relative_quantity != Some(true)).unwrap_or_default(),
                }))
            })
            .collect::<HashMap<_, _>>()
    }};
}

typed! {
    Fmi2Type(fmi2::instance::InstanceCS, Common)
    float Real(real: f64), integer Integer(integer: i32), boolean Boolean(boolean: i32),
}

fmi3! {
    float { Float32(float32: f32), Float64(float64: f64) }
    integer { Int8(int8: i8), UInt8(uint8: u8), Int16(int16: i16), UInt16(uint16: u16), Int32(int32: i32), UInt32(uint32: u32) }
    boolean { Boolean(boolean: bool) }
}

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Operation {
    #[display("import {}", _0.display())]
    Import(PathBuf),
    #[display("instantiate {}", _0.display())]
    Instantiate(PathBuf),
    Initialize,
    Set,
    Get,
    Step,
    Terminate,
}

// --- [SERVICES] ------------------------------------------------------------------------

enum Instance {
    Fmi2 { instance: Box<fmi2::instance::InstanceCS>, import: Fmi2Import, variables: Vec<(Fmi2Type, u32)>, batches: [Vec<Fmi2TypeBatch>; 2] },
    Fmi3 { instance: Box<fmi3::instance::InstanceCS>, import: Fmi3Import, variables: Vec<(Fmi3Type, u32)>, batches: [Vec<Fmi3TypeBatch>; 2] },
}

impl Instance {
    fn write(&mut self, input: &[f64], references: Option<&[usize]>) -> Result<(), DynamicsError> {
        versioned!(self, instance, variables, batches => {
            let mut selected = references.map(|ports| grouped(variables, ports)).transpose()?;
            let writes = selected.as_mut().unwrap_or(&mut batches[0]);
            writes.iter_mut().try_for_each(|batch| batch.gather(input))?;
            writes.iter().try_for_each(|batch| batch.store(instance))
        })
    }

    fn read(&mut self, output: &mut [f64]) -> Result<(), DynamicsError> { versioned!(self, instance, batches => batches[1].iter_mut().try_for_each(|batch| batch.fetch(instance, output))) }

    fn step(&mut self, time: Time, next: Time, cancel: &AtomicBool) -> Result<ControlFlow<Option<Time>>, DynamicsError> {
        let (time, requested, step) = (time.get::<second>(), next.get::<second>(), (next - time).get::<second>());
        match self {
            Self::Fmi2 { instance, .. } => {
                let settled = iter::chain(
                    [Ok(instance.do_step(time, step, true))],
                    iter::from_fn(|| {
                        (!cancel.load(Ordering::Relaxed)).then(|| {
                            thread::yield_now();
                            instance.do_step_status().map(FmiStatus::ok)
                        })
                    }),
                )
                .find(|settled| !matches!(settled, Ok(Ok(Fmi2Res::Pending))))
                .transpose()
                .map_err(failure(Operation::Step))?;
                match settled {
                    None | Some(Ok(Fmi2Res::Pending)) => instance.cancel_step().map(|_| ControlFlow::Break(None)),
                    Some(Ok(Fmi2Res::OK | Fmi2Res::Warning)) => Ok(ControlFlow::Continue(())),
                    Some(Err(Fmi2Error::Discard)) => instance
                        .terminated()
                        .and_then(|terminated| terminated.ok_or(Fmi2Error::Discard))
                        .and_then(|()| instance.last_successful_time())
                        .map(|last_successful_time| ControlFlow::Break(Some(Time::new::<second>(last_successful_time)))),
                    Some(Err(source @ (Fmi2Error::TypesPlatformMismatch(_) | Fmi2Error::Error | Fmi2Error::Fatal))) => Err(source),
                }
                .map_err(failure(Operation::Step))
            }
            Self::Fmi3 { instance, .. } => {
                let (mut event_handling_needed, mut terminate_simulation, mut early_return, mut last_successful_time) = (false, false, false, f64::NAN);
                instance.do_step(time, step, true, &mut event_handling_needed, &mut terminate_simulation, &mut early_return, &mut last_successful_time).map_err(failure(Operation::Step))?;
                last_successful_time.is_finite().ok_or(DynamicsError::Diverged { time: Some(Time::new::<second>(time)) })?;
                let resolution = requested.abs() - requested.abs().next_down();
                Ok(match (terminate_simulation, early_return, event_handling_needed) {
                    (false, false, false) if (last_successful_time - requested).abs() <= 2.0 * resolution => ControlFlow::Continue(()),
                    _ => ControlFlow::Break(Some(Time::new::<second>(last_successful_time))),
                })
            }
        }
    }
}

#[derive(derive_more::Debug, derive_more::AsRef)]
pub struct Fmu {
    #[debug(skip)]
    instance: Instance,
    tolerance: Option<f64>,
    stepping: bool,
    #[as_ref([Port])]
    ports: Vec<Port>,
}

impl Fmu {
    #[must_use]
    pub fn default_experiment(&self) -> &dyn DefaultExperiment { versioned!(&self.instance, import => import.model_description()) }

    pub(crate) fn set(&mut self, references: &[usize], values: &[f64]) -> Result<(), DynamicsError> { self.transact(|native| native.write(values, Some(references))) }

    pub(crate) fn initialize(&mut self, grid: &Grid, (references, values): (&[usize], &[f64]), (outgoing, outputs): (&[usize], &mut [f64])) -> Result<(), DynamicsError> {
        let variable = versioned!(&self.instance, import => import.model_description().co_simulation.as_ref().and_then(|co_simulation| co_simulation.can_handle_variable_communication_step_size));
        let (start, stop) = (grid.first().get::<second>(), grid.last().get::<second>());
        let magnitude = start.abs().max(stop.abs());
        let resolution = Time::new::<second>(2.0 * (magnitude - magnitude.next_down()));
        grid.as_ref()
            .array_windows()
            .map(|&[time, next]| next - time)
            .minmax()
            .into_option()
            .filter(|&(shortest, longest)| !longest.is_finite() || (variable != Some(true) && longest - shortest > resolution))
            .map_or(Ok(()), |(shortest, longest)| Err(DynamicsError::StepSizes { shortest, longest }))?;
        let (stop, tolerance) = ((start < stop).then_some(stop), self.tolerance.or_else(|| self.default_experiment().tolerance()));
        versioned!(&mut self.instance, variables, batches => {
            *batches = [references, outgoing].try_map(|ports| grouped(variables, ports))?;
        });
        versioned!(&mut self.instance, instance => FmiInstance::enter_initialization_mode(&mut **instance, tolerance, start, stop).map(drop).map_err(failure(Operation::Initialize)))?;
        self.transact(|native| native.write(values, None))?;
        versioned!(&mut self.instance, instance => FmiInstance::exit_initialization_mode(&mut **instance).map(drop).map_err(failure(Operation::Initialize)))?;
        self.stepping = true;
        self.transact(|native| native.read(outputs))
    }

    pub(crate) fn step(&mut self, time: Time, next: Time, cancel: &AtomicBool, written: &[f64], output: &mut [f64]) -> Result<ControlFlow<Option<Time>>, DynamicsError> {
        self.transact(|native| {
            native.write(written, None)?;
            match native.step(time, next, cancel)? {
                ControlFlow::Continue(()) => native.read(output).map(ControlFlow::Continue),
                ControlFlow::Break(reached) => Ok(ControlFlow::Break(reached)),
            }
        })
    }

    fn transact<T>(&mut self, transfer: impl FnOnce(&mut Instance) -> Result<T, DynamicsError>) -> Result<T, DynamicsError> {
        let result = transfer(&mut self.instance);
        self.stepping &=
            !matches!(result, Err(DynamicsError::Fmi { source: fmi::Error::Fmi2Error(Fmi2Error::Error | Fmi2Error::Fatal) | fmi::Error::Fmi3Error(Fmi3Error::Error | Fmi3Error::Fatal), .. }));
        result
    }

    pub(crate) fn terminate(&mut self) -> Result<(), DynamicsError> {
        core::mem::take(&mut self.stepping)
            .then(|| versioned!(&mut self.instance, instance => FmiInstance::terminate(&mut **instance).map(drop).map_err(failure(Operation::Terminate))))
            .transpose()
            .map(drop)
    }

    pub fn open(path: impl AsRef<Path>, tolerance: Option<f64>) -> Result<Self, DynamicsError> {
        fn numbered<S>(members: impl Iterator<Item = ((S, u32), String, Causality, Kind, Option<f64>)>) -> (Vec<(S, u32)>, Vec<Port>) {
            members.enumerate().map(|(reference, (variable, name, causality, kind, start))| (variable, Port { name, causality, reference, kind, start })).unzip()
        }
        fn extract<I>(mut file: File) -> Result<I, fmi::Error>
        where I: FmiImport {
            file.rewind()?;
            import::new(file)
        }
        let path = path.as_ref();
        let failed = |operation: fn(PathBuf) -> Operation| move |source| DynamicsError::Fmi { operation: operation(path.to_path_buf()), source };
        let file = File::open(path).map_err(fmi::Error::from).map_err(failed(Operation::Import))?;
        match import::peek_descr(&file).and_then(|description| description.version().map_err(fmi::Error::from)).map_err(failed(Operation::Import))?.major {
            2 => {
                let import = extract::<Fmi2Import>(file).map_err(failed(Operation::Import))?;
                let description = import.model_description();
                let units = units!(description, types, |definition| match &definition.elem {
                    SimpleTypeElement::Real(attributes) => Some((definition.name.as_str(), attributes.unit.as_deref(), attributes.relative_quantity)),
                    _ => None,
                });
                let real = |declared: Option<&str>| Kind::Real(declared.and_then(|name| units.get(name).copied()));
                let (variables, ports) = numbered(description.model_variables.variables.iter().filter_map(|variable| {
                    let (typed, kind, start) = match &variable.elem {
                        ScalarVariableElement::Real(attributes) => Some((Fmi2Type::Real, real(attributes.declared_type.as_deref()), attributes.start)),
                        ScalarVariableElement::Integer(integer) => Some((Fmi2Type::Integer, Kind::Integer, integer.start.map(f64::from))),
                        ScalarVariableElement::Enumeration => Some((Fmi2Type::Integer, Kind::Integer, None)),
                        ScalarVariableElement::Boolean(boolean) => Some((Fmi2Type::Boolean, Kind::Boolean, boolean.start.map(f64::from))),
                        ScalarVariableElement::String => None,
                    }?;
                    let causality = match variable.causality {
                        fmi2::schema::Causality::Parameter => Some(Causality::Parameter),
                        fmi2::schema::Causality::Input => Some(Causality::Input),
                        fmi2::schema::Causality::Output => Some(Causality::Output),
                        fmi2::schema::Causality::CalculatedParameter | fmi2::schema::Causality::Local | fmi2::schema::Causality::Independent => None,
                    }?;
                    Some(((typed, variable.value_reference), variable.name.clone(), causality, kind, start))
                }));
                let instance = import.instantiate_cs(&description.model_name, false, false).map_err(failed(Operation::Instantiate))?;
                Ok(Self { instance: Instance::Fmi2 { instance: Box::new(instance), import, variables, batches: Default::default() }, tolerance, stepping: false, ports })
            }
            3 => {
                let import = extract::<Fmi3Import>(file).map_err(failed(Operation::Import))?;
                let description = import.model_description();
                let units = units!(description, type_definitions, Fmi3Type::described);
                let real = |declared: Option<&str>| Kind::Real(declared.and_then(|name| units.get(name).copied()));
                let (variables, ports) = numbered(
                    description
                        .model_variables
                        .variables
                        .iter()
                        .filter_map(|variable| {
                            let (scalar, typed, kind, aliases, start) = Fmi3Type::decoded(variable, real)?;
                            let causality = match scalar.causality() {
                                fmi3::schema::Causality::Parameter => Some(Causality::Parameter),
                                fmi3::schema::Causality::Input => Some(Causality::Input),
                                fmi3::schema::Causality::Output => Some(Causality::Output),
                                fmi3::schema::Causality::CalculatedParameter
                                | fmi3::schema::Causality::StructuralParameter
                                | fmi3::schema::Causality::Local
                                | fmi3::schema::Causality::Independent
                                | fmi3::schema::Causality::Dependent => None,
                            }
                            .filter(|_| scalar.dimensions().is_empty())?;
                            let reference = scalar.value_reference();
                            Some(iter::once(scalar.name()).chain(aliases).map(move |name| ((typed, reference), name.to_owned(), causality, kind, start)))
                        })
                        .flatten(),
                );
                let instance = import.instantiate_cs(&description.model_name, false, false, false, true, &[]).map_err(failed(Operation::Instantiate))?;
                Ok(Self { instance: Instance::Fmi3 { instance: Box::new(instance), import, variables, batches: Default::default() }, tolerance, stepping: false, ports })
            }
            major => Err(DynamicsError::Version { path: path.to_path_buf(), major }),
        }
    }
}

impl Drop for Fmu {
    fn drop(&mut self) { let _termination = self.terminate(); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn first<T>(start: Option<&[T]>) -> Option<f64>
where T: Copy + Into<f64> {
    start?.first().copied().map(Into::into)
}

struct Batch<T> {
    references: Vec<u32>,
    positions: Vec<usize>,
    values: Vec<T>,
}

impl<T: Copy + Default + Into<f64>> Batch<T> {
    fn new(references: Vec<u32>, positions: Vec<usize>) -> Self {
        let values = vec![T::default(); references.len()];
        Self { references, positions, values }
    }

    fn gather(&mut self, input: &[f64], narrow: impl Fn(f64) -> Option<T>) -> Result<(), DynamicsError> {
        let refused = izip!(&self.references, &self.positions, &mut self.values)
            .filter_map(|(&reference, &position, target)| {
                let value = input[position];
                match narrow(value) {
                    Some(converted) => {
                        *target = converted;
                        None
                    }
                    None => Some((reference, value)),
                }
            })
            .collect();
        NEVec::try_from_vec(refused).map_or(Ok(()), |values| Err(DynamicsError::Narrowed { values }))
    }

    fn fetch<I, R, E>(&mut self, instance: &mut I, output: &mut [f64], getter: impl FnOnce(&mut I, &[u32], &mut [T]) -> Result<R, E>) -> Result<(), DynamicsError>
    where E: Into<fmi::Error> {
        getter(instance, &self.references, &mut self.values)
            .map_err(failure(Operation::Get))
            .map(|_| iter::zip(&self.positions, &self.values).for_each(|(&position, &value)| output[position] = value.into()))
    }
}

trait Scalar: Copy + Enum {
    type Batch;

    fn batch(self, references: Vec<u32>, positions: Vec<usize>) -> Self::Batch;
}

fn grouped<S>(variables: &[(S, u32)], ports: &[usize]) -> Result<Vec<S::Batch>, DynamicsError>
where S: Scalar {
    let mut groups = EnumMap::<S, (Vec<u32>, Vec<usize>)>::default();
    ports.iter().enumerate().try_for_each(|(position, &reference)| -> Result<(), DynamicsError> {
        let &(typed, value_reference) = variables.get(reference).ok_or(DynamicsError::Reference { reference })?;
        let (references, values) = &mut groups[typed];
        references.push(value_reference);
        values.push(position);
        Ok(())
    })?;
    Ok(groups.into_iter().filter(|(_, (references, _))| !references.is_empty()).map(|(kind, (references, positions))| kind.batch(references, positions)).collect())
}

const fn failure<E>(operation: Operation) -> impl FnOnce(E) -> DynamicsError
where E: Into<fmi::Error> {
    move |source| DynamicsError::Fmi { operation, source: source.into() }
}
