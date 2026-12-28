use std::collections::btree_map::Entry;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Arc, Once};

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

use crate::FieldId;

// --- [FORMULAS] -------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Formula {
    pub expression: String,
    pub bindings: BTreeMap<String, FieldId>,
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum FormulaError {
    #[error(transparent)]
    Parse(#[from] ParserDiagnostic),
    #[error("formula input {0:?} is bound more than once")]
    Duplicate(String),
    #[error("formula name {0:?} has no field binding")]
    Unbound(String),
    #[error("record formula reference {0:?} must name a field binding")]
    Reference(String),
    #[error("a formula local binding must be a name")]
    LocalBinding,
}

#[derive(Debug, Clone)]
pub struct Compiled(Arc<Program>);

#[derive(derive_more::Debug)]
struct Program {
    ast: ASTNode,
    inputs: Vec<(FieldId, BTreeSet<String>)>,
    #[debug(skip)]
    functions: BTreeMap<String, Arc<dyn Function>>,
    volatile: bool,
}

impl Formula {
    pub fn compile(&self) -> Result<Compiled, FormulaError> {
        static BUILTINS: Once = Once::new();
        let ast = parse_diagnostic(&self.expression)?;
        BUILTINS.call_once(load_builtins);
        let mut bindings = BTreeMap::new();
        self.bindings.iter().try_for_each(|(name, &field)| match bindings.entry(name.to_ascii_uppercase()) {
            Entry::Occupied(_) => Err(FormulaError::Duplicate(name.clone())),
            Entry::Vacant(entry) => {
                let _ = entry.insert(field);
                Ok(())
            }
        })?;
        let mut compiler = Compiler { bindings, ..Compiler::default() };
        compiler.visit(&ast, &mut Vec::new())?;
        let Compiler { inputs, functions, volatile, .. } = compiler;
        Ok(Compiled(Arc::new(Program { ast, inputs: inputs.into_iter().collect(), functions, volatile })))
    }
}

impl Compiled {
    pub fn dependencies(&self) -> impl ExactSizeIterator<Item = FieldId> + '_ {
        self.0.inputs.iter().map(|&(field, _)| field)
    }

    pub fn is_volatile(&self) -> bool { self.0.volatile }

    pub fn evaluate(&self, read: impl FnMut(FieldId) -> LiteralValue) -> LiteralValue {
        self.evaluate_with(&Evaluation::default(), read)
    }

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
        Interpreter::new(&context, "")
            .with_local_env(env)
            .evaluate_ast(&self.0.ast)
            .map_or_else(LiteralValue::Error, CalcValue::into_literal)
            .finite_or_num_error()
    }
}

// --- [DEPENDENCIES] ---------------------------------------------------------------------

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
            ASTNodeType::Reference { reference: ReferenceType::NamedRange(name), .. } => {
                let is_local = locals.iter().rev().any(|local| local.eq_ignore_ascii_case(name));
                match is_local {
                    true => Ok(()),
                    false => {
                        let key = name.to_ascii_uppercase();
                        let field = self.bindings.get(&key).ok_or_else(|| FormulaError::Unbound(name.clone()))?;
                        self.inputs.entry(*field).or_default().insert(key);
                        Ok(())
                    }
                }
            }
            ASTNodeType::Reference { original, .. } => Err(FormulaError::Reference(original.clone())),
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

    fn visit_function<'expr>(
        &mut self, name: &str, args: &'expr [ASTNode], locals: &mut Vec<&'expr str>,
    ) -> Result<(), FormulaError> {
        let style = resolve_for_arity("", name, args.len()).and_then(|resolved| {
            self.volatile |= resolved.function.volatile();
            self.functions.entry(name.to_uppercase()).or_insert(resolved.function);
            resolved.semantics.contract?.precision.map(|contract| contract.arguments)
        });
        let mark = locals.len();
        let visited = match (style, args.split_last()) {
            (Some(FunctionArgumentDependencyContract::LocalBindingPairs), Some((body, pairs))) => {
                pairs
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .try_for_each(|[name, value]| {
                        let name = binding(name)?;
                        self.visit(value, locals)?;
                        locals.push(name);
                        Ok(())
                    })
                    .and_then(|()| self.visit(body, locals))
            }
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

fn binding(node: &ASTNode) -> Result<&str, FormulaError> {
    match &node.node_type {
        ASTNodeType::Reference { reference: ReferenceType::NamedRange(name), .. } => Ok(name),
        ASTNodeType::Reference { original, .. } => Err(FormulaError::Reference(original.clone())),
        _ => Err(FormulaError::LocalBinding),
    }
}

// --- [EVALUATION] -----------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Evaluation {
    pub instant: DateTime<FixedOffset>,
    pub seed: u64,
    pub epoch: u64,
    #[serde(with = "date_system")]
    pub date_system: DateSystem,
}

impl Default for Evaluation {
    fn default() -> Self {
        Self { instant: DateTime::UNIX_EPOCH.fixed_offset(), seed: 0, epoch: 0, date_system: DateSystem::Excel1900 }
    }
}

mod date_system {
    use formualizer_common::DateSystem;
    use serde::{Deserialize, Deserializer, Serializer};

    pub(super) fn serialize<S: Serializer>(system: &DateSystem, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(system)
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<DateSystem, D::Error> {
        let system = String::deserialize(deserializer)?;
        [DateSystem::Excel1900, DateSystem::Excel1904].into_iter().find(|value| value.to_string() == system)
            .ok_or_else(|| serde::de::Error::custom(format_args!("unrecognized Excel date system {system}")))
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
    fn resolve_range_reference(
        &self, _: Option<&str>, _: Option<u32>, _: Option<u32>, _: Option<u32>, _: Option<u32>,
    ) -> Result<Box<dyn Range>, ExcelError> {
        Err(ExcelErrorKind::Ref.into())
    }
}

impl NamedRangeResolver for Context<'_> {
    fn resolve_named_range_reference(&self, _: &str) -> Result<Vec<Vec<LiteralValue>>, ExcelError> { Err(ExcelErrorKind::Name.into()) }
}

impl TableResolver for Context<'_> {
    fn resolve_table_reference(&self, _: &TableReference) -> Result<Box<dyn Table>, ExcelError> { Err(ExcelErrorKind::Ref.into()) }
}
