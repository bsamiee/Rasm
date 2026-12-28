use std::collections::btree_map::Entry;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use chrono::{DateTime, FixedOffset};
use formualizer_common::{DateSystem, ExcelError, ExcelErrorKind, LiteralValue};
use formualizer_eval::builtins::load_builtins;
use formualizer_eval::function::Function;
use formualizer_eval::function_contract::FunctionArgumentDependencyContract;
use formualizer_eval::function_registry::resolve_for_arity;
use formualizer_eval::interpreter::{Interpreter, LocalBinding, LocalEnv};
use formualizer_eval::timezone::{ClockProvider, FixedClock, TimeZoneSpec};
use formualizer_eval::traits::{
    CalcValue, EvaluationContext, FunctionProvider, NamedRangeResolver, Range, RangeResolver, ReferenceResolver, Resolver, SourceResolver, Table, TableResolver, VolatileLevel,
};
use formualizer_parse::parser::{ReferenceType, TableReference};
use formualizer_parse::{ASTNode, ASTNodeType, ParserDiagnostic, parse_diagnostic};
use serde::{Deserialize as _, Deserializer, Serializer};

use crate::FieldId;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ERRORS]

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum ReferenceError {
    #[display("is bound more than once")]
    Duplicate,
    #[display("has no field binding")]
    Unbound,
    #[display("must name a field binding")]
    Reference,
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum FormulaError {
    #[error(transparent)]
    Parse(#[from] ParserDiagnostic),
    #[error("formula input {name:?} {reason}")]
    Input { name: String, reason: ReferenceError },
    #[error("a formula local binding must be a name")]
    LocalBinding,
}

// --- [COMPILATION]

#[derive(derive_more::Debug)]
struct Program {
    ast: ASTNode,
    inputs: Vec<(FieldId, BTreeSet<String>)>,
    #[debug(skip)]
    functions: BTreeMap<String, Arc<dyn Function>>,
    volatile: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Formula {
    pub expression: String,
    pub bindings: BTreeMap<String, FieldId>,
}

impl Formula {
    pub fn compile(&self) -> Result<Compiled, FormulaError> {
        let ast = parse_diagnostic(&self.expression)?;
        load_builtins();
        let mut bindings = BTreeMap::new();
        self.bindings.iter().try_for_each(|(name, &field)| match bindings.entry(name.to_ascii_uppercase()) {
            Entry::Occupied(_) => Err(FormulaError::Input { name: name.clone(), reason: ReferenceError::Duplicate }),
            Entry::Vacant(entry) => {
                entry.insert(field);
                Ok(())
            }
        })?;
        let mut compiler = Compiler { bindings, ..Compiler::default() };
        compiler.visit(&ast, &mut Vec::new())?;
        let Compiler { inputs, functions, volatile, .. } = compiler;
        Ok(Compiled(Arc::new(Program { ast, inputs: inputs.into_iter().collect(), functions, volatile })))
    }
}

#[derive(Default)]
struct Compiler {
    bindings: BTreeMap<String, FieldId>,
    inputs: BTreeMap<FieldId, BTreeSet<String>>,
    functions: BTreeMap<String, Arc<dyn Function>>,
    volatile: bool,
}

impl Compiler {
    fn visit<'expr>(&mut self, node: &'expr ASTNode, locals: &mut Vec<&'expr str>) -> Result<(), FormulaError> {
        match &node.node_type {
            ASTNodeType::Reference { reference: ReferenceType::NamedRange(name), .. } if locals.iter().rev().any(|local| local.eq_ignore_ascii_case(name)) => Ok(()),
            ASTNodeType::Reference { reference: ReferenceType::NamedRange(name), .. } => {
                let key = name.to_ascii_uppercase();
                let field = self.bindings.get(&key).ok_or_else(|| FormulaError::Input { name: name.clone(), reason: ReferenceError::Unbound })?;
                self.inputs.entry(*field).or_default().insert(key);
                Ok(())
            }
            ASTNodeType::Reference { original, .. } => Err(FormulaError::Input { name: original.clone(), reason: ReferenceError::Reference }),
            ASTNodeType::UnaryOp { expr, .. } => self.visit(expr, locals),
            ASTNodeType::BinaryOp { left, right, .. } => {
                self.visit(left, locals)?;
                self.visit(right, locals)
            }
            ASTNodeType::Function { name, args } => self.visit_function(name, args, locals),
            ASTNodeType::Call { callee, args } => {
                self.visit(callee, locals)?;
                args.iter().try_for_each(|arg| self.visit(arg, locals))
            }
            ASTNodeType::Array(rows) => rows.iter().flatten().try_for_each(|item| self.visit(item, locals)),
            ASTNodeType::Literal(_) | ASTNodeType::Omitted => Ok(()),
        }
    }

    fn visit_function<'expr>(&mut self, function: &str, args: &'expr [ASTNode], locals: &mut Vec<&'expr str>) -> Result<(), FormulaError> {
        let style = resolve_for_arity("", function, args.len()).and_then(|resolved| {
            self.volatile |= resolved.function.volatile();
            self.functions.entry(function.to_uppercase()).or_insert(resolved.function);
            resolved.semantics.contract?.precision.map(|contract| contract.arguments)
        });
        let mark = locals.len();
        let visited = match (style, args.split_last()) {
            (Some(FunctionArgumentDependencyContract::LocalBindingPairs), Some((body, pairs))) => pairs
                .as_chunks::<2>()
                .0
                .iter()
                .try_for_each(|[name, value]| {
                    let name = binding(name)?;
                    self.visit(value, locals)?;
                    locals.push(name);
                    Ok(())
                })
                .and_then(|()| self.visit(body, locals)),
            (Some(FunctionArgumentDependencyContract::LambdaParameters), Some((body, names))) => names
                .iter()
                .try_for_each(|name| {
                    locals.push(binding(name)?);
                    Ok(())
                })
                .and_then(|()| self.visit(body, locals)),
            _ => args.iter().try_for_each(|arg| self.visit(arg, locals)),
        };
        locals.truncate(mark);
        visited
    }
}

// --- [EVALUATION]

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Evaluation {
    pub instant: DateTime<FixedOffset>,
    pub seed: u64,
    pub epoch: u64,
    #[serde(serialize_with = "serialize_date_system", deserialize_with = "deserialize_date_system")]
    pub date_system: DateSystem,
}

impl Default for Evaluation {
    fn default() -> Self { Self { instant: DateTime::UNIX_EPOCH.fixed_offset(), seed: 0, epoch: 0, date_system: DateSystem::Excel1900 } }
}

#[derive(Debug, Clone)]
pub struct Compiled(Arc<Program>);

impl Compiled {
    pub fn dependencies(&self) -> impl ExactSizeIterator<Item = FieldId> + '_ { self.0.inputs.iter().map(|&(field, _)| field) }

    #[must_use]
    pub fn is_volatile(&self) -> bool { self.0.volatile }

    pub fn evaluate(&self, read: impl FnMut(FieldId) -> LiteralValue) -> LiteralValue { self.evaluate_with(&Evaluation::default(), read) }

    pub fn evaluate_with(&self, evaluation: &Evaluation, mut read: impl FnMut(FieldId) -> LiteralValue) -> LiteralValue {
        let env = self.0.inputs.iter().fold(LocalEnv::default(), |env, (field, names)| {
            let value = read(*field).finite_or_num_error();
            let mut names = names.iter();
            let last = names.next_back();
            let env = names.fold(env, |env, name| env.with_binding(name, LocalBinding::Value(value.clone())));
            match last {
                Some(name) => env.with_binding(name, LocalBinding::Value(value)),
                None => env,
            }
        });
        let timezone = TimeZoneSpec::FixedOffsetSeconds(evaluation.instant.offset().local_minus_utc());
        let clock = FixedClock::new(evaluation.instant.to_utc(), timezone);
        let context = Context { evaluation, clock, functions: &self.0.functions };
        Interpreter::new(&context, "").with_local_env(env).evaluate_ast(&self.0.ast).map_or_else(LiteralValue::Error, CalcValue::into_literal).finite_or_num_error()
    }
}

struct Context<'record> {
    evaluation: &'record Evaluation,
    clock: FixedClock,
    functions: &'record BTreeMap<String, Arc<dyn Function>>,
}

impl EvaluationContext for Context<'_> {
    fn clock(&self) -> &dyn ClockProvider { &self.clock }

    fn volatile_level(&self) -> VolatileLevel { VolatileLevel::OnRecalc }

    fn workbook_seed(&self) -> u64 { self.evaluation.seed }

    fn recalc_epoch(&self) -> u64 { self.evaluation.epoch }

    fn date_system(&self) -> DateSystem { self.evaluation.date_system }
}

impl FunctionProvider for Context<'_> {
    fn get_function(&self, ns: &str, name: &str) -> Option<Arc<dyn Function>> {
        ns.is_empty().then_some(())?;
        self.functions.get(name).or_else(|| self.functions.get(&name.to_uppercase())).cloned()
    }
}

impl Resolver for Context<'_> {}
impl SourceResolver for Context<'_> {}

impl ReferenceResolver for Context<'_> {
    fn resolve_cell_reference(&self, _: Option<&str>, _: u32, _: u32) -> Result<LiteralValue, ExcelError> { Err(ExcelErrorKind::Ref.into()) }
}

impl RangeResolver for Context<'_> {
    fn resolve_range_reference(&self, _: Option<&str>, _: Option<u32>, _: Option<u32>, _: Option<u32>, _: Option<u32>) -> Result<Box<dyn Range>, ExcelError> { Err(ExcelErrorKind::Ref.into()) }
}

impl NamedRangeResolver for Context<'_> {
    fn resolve_named_range_reference(&self, _: &str) -> Result<Vec<Vec<LiteralValue>>, ExcelError> { Err(ExcelErrorKind::Name.into()) }
}

impl TableResolver for Context<'_> {
    fn resolve_table_reference(&self, _: &TableReference) -> Result<Box<dyn Table>, ExcelError> { Err(ExcelErrorKind::Ref.into()) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn binding(node: &ASTNode) -> Result<&str, FormulaError> {
    match &node.node_type {
        ASTNodeType::Reference { reference: ReferenceType::NamedRange(name), .. } => Ok(name),
        ASTNodeType::Reference { original, .. } => Err(FormulaError::Input { name: original.clone(), reason: ReferenceError::Reference }),
        _ => Err(FormulaError::LocalBinding),
    }
}

fn serialize_date_system<S>(system: &impl core::fmt::Display, serializer: S) -> Result<S::Ok, S::Error>
where S: Serializer {
    serializer.collect_str(system)
}

fn deserialize_date_system<'de, D>(deserializer: D) -> Result<DateSystem, D::Error>
where D: Deserializer<'de> {
    match String::deserialize(deserializer)?.as_str() {
        "1900" => Ok(DateSystem::Excel1900),
        "1904" => Ok(DateSystem::Excel1904),
        other => Err(serde::de::Error::unknown_variant(other, &["1900", "1904"])),
    }
}
