use core::iter;
use core::ops::ControlFlow;
use core::sync::atomic::{AtomicBool, Ordering};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::thread;

use fmi::fmi2::import::Fmi2Import;
use fmi::fmi2::instance::{CoSimulation as _, Common};
use fmi::fmi2::schema::{ScalarVariableElement, SimpleTypeElement};
use fmi::fmi2::{self, Fmi2Error, Fmi2Res};
use fmi::fmi3::import::Fmi3Import;
use fmi::fmi3::schema::{ArrayableVariableTrait, InitializableVariableTrait as _, TypeDefinition, TypedVariableTrait as _, Variable};
use fmi::fmi3::{self, CoSimulation as _, Fmi3Error, Fmi3Model as _, GetSet};
use fmi::import::{from_path, peek_descr_path};
use fmi::schema::traits::{DefaultExperiment, FmiModelDescription as _};
use fmi::traits::{FmiImport as _, FmiInstance, FmiStatus};
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use uom::si::f64::Time;
use uom::si::time::second;

use crate::{BaseUnit, Causality, DynamicsError, Grid, Kind, Operation, Port};

// --- [TYPES] ---------------------------------------------------------------------------

macro_rules! fmi3 {
    (
        float { $($float:ident($float_name:ident: $float_type:ty)),+ $(,)? }
        integer { $($integer:ident($integer_name:ident: $integer_type:ty)),+ $(,)? }
        boolean { $($boolean:ident($boolean_name:ident: $boolean_type:ty)),+ $(,)? }
    ) => {
        #[derive(Clone, Copy, enum_map::Enum)]
        enum Fmi3Type {
            $($float,)+
            $($integer,)+
            $($boolean,)+
        }

        impl Fmi3Type {
            fn stored(self, instance: &mut fmi3::instance::InstanceCS, held: &[u32], written: Vec<f64>) -> Result<(), DynamicsError> {
                match self {
                    $(Self::$float => stored(
                        instance,
                        held,
                        written,
                        |value| Some(value.cast::<$float_type>()).filter(|narrowed| narrowed.is_finite() || !value.is_finite()),
                        GetSet::${concat(set_, $float_name)},
                    ),)+
                    $(Self::$integer => stored(instance, held, written, |value| value.round().to_int_checked::<$integer_type>(), GetSet::${concat(set_, $integer_name)}),)+
                    $(Self::$boolean => stored(instance, held, written, |value| Some::<$boolean_type>(value != 0.0), GetSet::${concat(set_, $boolean_name)}),)+
                }
            }

            fn fetched(self, instance: &mut fmi3::instance::InstanceCS, held: &[u32]) -> Result<Vec<f64>, DynamicsError> {
                match self {
                    $(Self::$float => fetched(instance, held, GetSet::${concat(get_, $float_name)}),)+
                    $(Self::$integer => fetched(instance, held, GetSet::${concat(get_, $integer_name)}),)+
                    $(Self::$boolean => fetched(instance, held, GetSet::${concat(get_, $boolean_name)}),)+
                }
            }

            fn described(definition: &TypeDefinition) -> Option<(&str, Option<&str>, Option<bool>)> {
                match definition {
                    $(TypeDefinition::$float(attributes) => Some((attributes.name.as_str(), attributes.unit.as_deref(), attributes.relative_quantity)),)+
                    _ => None,
                }
            }

            fn decoded(variable: &Variable, real: impl Fn(Option<&str>) -> Kind) -> Option<(&dyn ArrayableVariableTrait, Self, Kind, Vec<String>, Option<f64>)> {
                match variable {
                    $(Variable::$float(held) => Some((held, Self::$float, real(held.declared_type()), held.aliases.iter().map(|alias| alias.name.clone()).collect(), first(held.start()))),)+
                    $(Variable::$integer(held) => Some((held, Self::$integer, Kind::Integer, held.aliases.iter().map(|alias| alias.name.clone()).collect(), first(held.start()))),)+
                    $(Variable::$boolean(held) => Some((held, Self::$boolean, Kind::Boolean, held.aliases.iter().map(|alias| alias.name.clone()).collect(), first(held.start()))),)+
                    _ => None,
                }
            }
        }
    };
}

macro_rules! versioned {
    ($held:expr, $field:ident => $body:expr) => {
        match $held {
            Instance::Fmi2 { $field, .. } => $body,
            Instance::Fmi3 { $field, .. } => $body,
        }
    };
}

#[derive(Clone, Copy, enum_map::Enum)]
enum Fmi2Type {
    Real,
    Integer,
    Boolean,
}

fmi3! {
    float { Float32(float32: f32), Float64(float64: f64) }
    integer { Int8(int8: i8), UInt8(uint8: u8), Int16(int16: i16), UInt16(uint16: u16), Int32(int32: i32), UInt32(uint32: u32) }
    boolean { Boolean(boolean: bool) }
}

// --- [SERVICES] ------------------------------------------------------------------------

enum Instance {
    Fmi2 { instance: Box<fmi2::instance::InstanceCS>, import: Fmi2Import, variables: Vec<(Fmi2Type, u32)> },
    Fmi3 { instance: Box<fmi3::instance::InstanceCS>, import: Fmi3Import, variables: Vec<(Fmi3Type, u32)> },
}

#[derive(derive_more::Debug, derive_more::AsRef)]
pub struct Fmu {
    #[debug(skip)]
    instance: Instance,
    tolerance: Option<f64>,
    #[as_ref([Port])]
    ports: Vec<Port>,
}

impl Fmu {
    #[must_use]
    pub fn default_experiment(&self) -> &dyn DefaultExperiment { versioned!(&self.instance, import => import.model_description()) }

    pub(crate) fn set(&mut self, references: &[usize], values: &[f64]) -> Result<(), DynamicsError> {
        let members = iter::zip(references.iter().copied(), values.iter().copied());
        match &mut self.instance {
            Instance::Fmi2 { instance, variables, .. } => grouped(variables, members)?.try_for_each(|(typed, held, written)| match typed {
                Fmi2Type::Real => stored(&mut **instance, &held, written, Some, Common::set_real),
                Fmi2Type::Integer => stored(&mut **instance, &held, written, |value| value.round().to_int_checked::<i32>(), Common::set_integer),
                Fmi2Type::Boolean => stored(&mut **instance, &held, written, |value| Some(i32::from(value != 0.0)), Common::set_boolean),
            }),
            Instance::Fmi3 { instance, variables, .. } => grouped(variables, members)?.try_for_each(|(typed, held, written)| typed.stored(instance, &held, written)),
        }
    }

    pub(crate) fn get(&mut self, references: &[usize], values: &mut [f64]) -> Result<(), DynamicsError> {
        fn gathered<S>(variables: &[(S, u32)], references: &[usize], values: &mut [f64], mut fetch: impl FnMut(S, &[u32]) -> Result<Vec<f64>, DynamicsError>) -> Result<(), DynamicsError>
        where S: Copy + enum_map::Enum {
            grouped(variables, iter::zip(references.iter().copied(), values))?
                .try_for_each(|(typed, held, slots)| fetch(typed, &held).map(|fetched| iter::zip(slots, fetched).for_each(|(slot, value)| *slot = value)))
        }
        match &mut self.instance {
            Instance::Fmi2 { instance, variables, .. } => gathered(variables, references, values, |typed, held| match typed {
                Fmi2Type::Real => fetched(&mut **instance, held, Common::get_real),
                Fmi2Type::Integer => fetched(&mut **instance, held, Common::get_integer),
                Fmi2Type::Boolean => fetched(&mut **instance, held, Common::get_boolean),
            }),
            Instance::Fmi3 { instance, variables, .. } => gathered(variables, references, values, |typed, held| typed.fetched(instance, held)),
        }
    }

    pub(crate) fn initialize(&mut self, grid: &Grid) -> Result<(), DynamicsError> {
        let variable = versioned!(&self.instance, import => import.model_description().co_simulation.as_ref().and_then(|co_simulation| co_simulation.can_handle_variable_communication_step_size));
        let (start, stop) = (grid.first().get::<second>(), grid.last().get::<second>());
        match variable {
            Some(true) => Ok(()),
            Some(false) | None => grid
                .as_ref()
                .array_windows()
                .map(|&[time, next]| next - time)
                .minmax()
                .into_option()
                .filter(|&(shortest, longest)| longest - shortest > Time::new::<second>(2.0 * (stop.abs().next_up() - stop.abs())))
                .map_or(Ok(()), |(shortest, longest)| Err(DynamicsError::StepSizes { shortest, longest })),
        }?;
        let (stop, tolerance) = (Some(stop), self.tolerance.or_else(|| self.default_experiment().tolerance()));
        versioned!(&mut self.instance, instance => FmiInstance::enter_initialization_mode(&mut **instance, tolerance, start, stop).map(drop).map_err(failure(Operation::Initialize)))
    }

    pub(crate) fn exit(&mut self) -> Result<(), DynamicsError> {
        versioned!(&mut self.instance, instance => FmiInstance::exit_initialization_mode(&mut **instance).map(drop).map_err(failure(Operation::Initialize)))
    }

    pub(crate) fn step(&mut self, time: Time, step: Time, cancel: &AtomicBool) -> Result<ControlFlow<Option<Time>>, DynamicsError> {
        let (time, step) = (time.get::<second>(), step.get::<second>());
        match &mut self.instance {
            Instance::Fmi2 { instance, .. } => {
                let settled = iter::chain(
                    [instance.do_step(time, step, true)],
                    iter::from_fn(|| {
                        (!cancel.load(Ordering::Relaxed)).then(|| {
                            thread::yield_now();
                            instance.do_step_status().and_then(FmiStatus::ok)
                        })
                    }),
                )
                .find(|settled| !matches!(settled, Ok(Fmi2Res::Pending)));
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
            Instance::Fmi3 { instance, .. } => {
                let (mut event_handling_needed, mut terminate_simulation, mut early_return, mut last_successful_time) = (false, false, false, time);
                let stepped = instance.do_step(time, step, true, &mut event_handling_needed, &mut terminate_simulation, &mut early_return, &mut last_successful_time);
                match (stepped, terminate_simulation) {
                    (Ok(_) | Err(Fmi3Error::Discard), true) => Ok(ControlFlow::Break(Some(Time::new::<second>(last_successful_time)))),
                    (Ok(_), false) => Ok(ControlFlow::Continue(())),
                    (Err(source), _) => Err(failure(Operation::Step)(source)),
                }
            }
        }
    }

    pub(crate) fn terminate(&mut self) -> Result<(), DynamicsError> {
        versioned!(&mut self.instance, instance => FmiInstance::terminate(&mut **instance).map(drop).map_err(failure(Operation::Terminate)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn fmu(path: impl AsRef<Path>, tolerance: Option<f64>) -> Result<Fmu, DynamicsError> {
    fn numbered<S>(members: impl Iterator<Item = ((S, u32), String, Causality, Kind, Option<f64>)>) -> (Vec<(S, u32)>, Vec<Port>) {
        members.enumerate().map(|(reference, (variable, name, causality, kind, start))| (variable, Port { name, causality, reference, kind, start })).unzip()
    }
    let path = path.as_ref();
    let failed = |operation: fn(PathBuf) -> Operation| move |source| DynamicsError::Fmi { operation: operation(path.to_path_buf()), source };
    let base_unit = |exponents: [Option<i32>; 8], factor: Option<f64>, offset: Option<f64>, relative_quantity: Option<bool>| BaseUnit {
        exponents: exponents.map(Option::unwrap_or_default),
        factor: factor.unwrap_or(1.0),
        offset: offset.filter(|_| relative_quantity != Some(true)).unwrap_or_default(),
    };
    match peek_descr_path(path).and_then(|description| description.version().map_err(fmi::Error::from)).map_err(failed(Operation::Import))?.major {
        2 => {
            let import = from_path::<Fmi2Import>(path).map_err(failed(Operation::Import))?;
            let description = import.model_description();
            let bases =
                description.unit_definitions.iter().flat_map(|definitions| &definitions.units).filter_map(|unit| Some((unit.name.as_str(), unit.base_unit.as_ref()?))).collect::<HashMap<_, _>>();
            let units = description
                .type_definitions
                .iter()
                .flat_map(|definitions| &definitions.types)
                .filter_map(|definition| match &definition.elem {
                    SimpleTypeElement::Real(attributes) => bases.get(attributes.unit.as_deref()?).map(|base| {
                        (definition.name.as_str(), base_unit([base.kg, base.m, base.s, base.a, base.k, base.mol, base.cd, base.rad], base.factor, base.offset, attributes.relative_quantity))
                    }),
                    _ => None,
                })
                .collect::<HashMap<_, _>>();
            let (variables, ports) = numbered(description.model_variables.variables.iter().filter_map(|variable| {
                let (typed, kind, start) = match &variable.elem {
                    ScalarVariableElement::Real(real) => Some((Fmi2Type::Real, Kind::Real(real.declared_type.as_deref().and_then(|declared| units.get(declared).copied())), real.start)),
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
            Ok(Fmu { instance: Instance::Fmi2 { instance: Box::new(instance), import, variables }, tolerance, ports })
        }
        3 => {
            let import = from_path::<Fmi3Import>(path).map_err(failed(Operation::Import))?;
            let description = import.model_description();
            let bases =
                description.unit_definitions.iter().flat_map(|definitions| &definitions.units).filter_map(|unit| Some((unit.name.as_str(), unit.base_unit.as_ref()?))).collect::<HashMap<_, _>>();
            let units = description
                .type_definitions
                .iter()
                .flat_map(|definitions| &definitions.type_definitions)
                .filter_map(|definition| {
                    Fmi3Type::described(definition).and_then(|(name, unit, relative_quantity)| {
                        bases.get(unit?).map(|base| (name, base_unit([base.kg, base.m, base.s, base.a, base.k, base.mol, base.cd, base.rad], base.factor, base.offset, relative_quantity)))
                    })
                })
                .collect::<HashMap<_, _>>();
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
                        Some(iter::once(scalar.name().to_owned()).chain(aliases).map(move |name| ((typed, reference), name, causality, kind, start)))
                    })
                    .flatten(),
            );
            let instance = import.instantiate_cs(&description.model_name, false, false, false, false, &[]).map_err(failed(Operation::Instantiate))?;
            Ok(Fmu { instance: Instance::Fmi3 { instance: Box::new(instance), import, variables }, tolerance, ports })
        }
        major => Err(DynamicsError::Version { path: path.to_path_buf(), major }),
    }
}

fn first<T>(start: Option<&[T]>) -> Option<f64>
where T: Copy + Into<f64> {
    start?.first().copied().map(Into::into)
}

fn stored<I, T, R, E>(
    instance: &mut I,
    value_references: &[u32],
    written: Vec<f64>,
    narrow: impl Fn(f64) -> Option<T>,
    setter: impl FnOnce(&mut I, &[u32], &[T]) -> Result<R, E>,
) -> Result<(), DynamicsError>
where
    E: Into<fmi::Error>,
{
    let (narrowed, refused): (Vec<_>, Vec<_>) = iter::zip(value_references, written).partition_map(|(&reference, value)| narrow(value).map_or(Either::Right((reference, value)), Either::Left));
    NEVec::try_from_vec(refused).map_or_else(|| setter(instance, value_references, &narrowed).map(drop).map_err(failure(Operation::Set)), |values| Err(DynamicsError::Narrowed { values }))
}

fn fetched<I, T, R, E>(instance: &mut I, value_references: &[u32], getter: impl FnOnce(&mut I, &[u32], &mut [T]) -> Result<R, E>) -> Result<Vec<f64>, DynamicsError>
where
    T: Clone + Default,
    f64: From<T>,
    E: Into<fmi::Error>,
{
    let mut values = vec![T::default(); value_references.len()];
    getter(instance, value_references, &mut values).map_err(failure(Operation::Get)).map(|_| values.into_iter().map(f64::from).collect())
}

fn grouped<S, M>(variables: &[(S, u32)], members: impl IntoIterator<Item = (usize, M)>) -> Result<impl Iterator<Item = (S, Vec<u32>, Vec<M>)>, DynamicsError>
where S: Copy + enum_map::Enum {
    members
        .into_iter()
        .map(|(reference, member)| variables.get(reference).map(|&(typed, value_reference)| (typed.into_usize(), (value_reference, member))).ok_or(DynamicsError::Reference { reference }))
        .process_results(|resolved| resolved.into_group_map())
        .map(|groups| {
            groups.into_iter().map(|(index, entries)| {
                let (held, carried): (Vec<u32>, Vec<M>) = entries.into_iter().unzip();
                (S::from_usize(index), held, carried)
            })
        })
}

const fn failure<E>(operation: Operation) -> impl FnOnce(E) -> DynamicsError
where E: Into<fmi::Error> {
    move |source| DynamicsError::Fmi { operation, source: source.into() }
}
