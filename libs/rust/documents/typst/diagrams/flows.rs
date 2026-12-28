use core::hash::Hash;

use csv::Writer;
use ecow::eco_format;
use indexmap::map::Entry;
use indexmap::{IndexMap, IndexSet};
use itertools::Itertools as _;
use merman::DiagramFamilyId;
use rustc_hash::FxHashMap;
use typst::diag::{At as _, HintedStrResult, SourceResult};
use typst::foundations::calc::DecNum;
use typst::foundations::{Array, Dict, FromValue, IntoValue, Str, Value, dict, format_str, func, ops};
use typst::loading::yaml;
use typst::syntax::{Span, Spanned};
use typst::visualize::Color;

use crate::TypstError;
use crate::diagnostics::typst_error;

// --- [TRANSFERS] -----------------------------------------------------------------------

#[derive(Debug)]
pub struct Flows<K, V> {
    nodes: IndexSet<K>,
    edges: IndexMap<[usize; 2], V>,
}

impl<K: Eq + Hash, V: Copy + IntoValue + FromValue> Flows<K, V> {
    pub fn new(transfers: impl IntoIterator<Item = ([K; 2], V)>) -> Result<Self, TypstError> {
        Self::aggregate(transfers.into_iter().map(Ok)).at(Span::detached()).map_err(|errors| typst_error(None, &errors))
    }

    fn aggregate(mut transfers: impl Iterator<Item = HintedStrResult<([K; 2], V)>>) -> HintedStrResult<Self> {
        let mut nodes = IndexSet::new();
        let mut edges = IndexMap::<_, V>::new();
        transfers.try_for_each(|entry| -> HintedStrResult<()> {
            let (pair, amount) = entry?;
            let edge = edges.entry(pair.map(|key| nodes.insert_full(key).0));
            let sum = match &edge {
                Entry::Occupied(previous) => ops::add((*previous.get()).into_value(), amount.into_value())?.cast()?,
                Entry::Vacant(_) => amount,
            };
            _ = edge.insert_entry(sum);
            Ok(())
        })?;
        Ok(Self { nodes, edges })
    }
}

impl<K, V: Copy + IntoValue> Flows<K, V> {
    pub fn transfers(&self) -> impl ExactSizeIterator<Item = ([&K; 2], V)> {
        self.edges.iter().map(|(&pair, &amount)| (pair.map(|index| &self.nodes[index]), amount))
    }

    pub fn source(&self, mut node: impl FnMut(&K) -> (Str, Option<Color>), frontmatter: Dict) -> Result<Str, TypstError> {
        self.encode(Span::detached(), |key| {
            let (label, color) = node(key);
            Ok((label, color.map_or(Value::Auto, Value::Color)))
        }, frontmatter).map_err(|errors| typst_error(None, &errors))
    }

    fn totals(&self) -> HintedStrResult<Vec<[Value; 2]>> {
        let mut totals = vec![[Value::Int(0), Value::Int(0)]; self.nodes.len()];
        self.edges.iter().try_for_each(|(&[from, to], &amount)| {
            [(from, 0), (to, 1)].into_iter().try_for_each(|(index, side)| -> HintedStrResult<()> {
                let total = &mut totals[index][side];
                *total = ops::add(total.clone(), amount.into_value())?;
                Ok(())
            })
        })?;
        Ok(totals)
    }

    fn encode(&self, span: Span, mut node: impl FnMut(&K) -> HintedStrResult<(Str, Value)>, mut frontmatter: Dict) -> SourceResult<Str> {
        let family = DiagramFamilyId::SANKEY.as_str();
        let section = |dict: &mut Dict, key| dict.take(key).ok().map(Value::cast::<Dict>).transpose().at(span).map(Option::unwrap_or_default);
        let mut config = section(&mut frontmatter, "config")?;
        let mut settings = section(&mut config, family)?;
        let defaults = section(&mut settings, "nodeColors")?;
        let site = merman::default_site_config();
        let default = |key| site.get_path(&[family, key]);
        let show = settings.get("showValues").ok().cloned().map(Value::cast::<bool>).transpose().at(span)?
            .or_else(|| default("showValues")?.as_bool()).unwrap_or_default();
        let padding = match settings.get("nodePadding") {
            Ok(Value::Str(text)) => text.as_str().trim().parse().ok(),
            Ok(value) => value.clone().cast::<f64>().ok(),
            Err(_) => None,
        }.or_else(|| default("nodePadding")?.as_f64());
        let [prefix, suffix] = ["prefix", "suffix"].map(|key| match settings.get(key) {
            Ok(Value::Str(text)) => text.as_str(),
            _ => "",
        });
        let totals = show.then(|| self.totals()).transpose().at(span)?;
        let mut repetitions = FxHashMap::default();
        let mut colors = Dict::new();
        let ids = self.nodes.iter().enumerate().map(|(index, key)| {
            let (label, paint) = node(key)?;
            let paint = match paint {
                Value::Auto => defaults.get(&label).cloned().unwrap_or_default(),
                other => other,
            };
            let caption = match label.as_str().trim() {
                "" => "\u{2060}",
                trimmed => trimmed,
            };
            let label = match &totals {
                Some(totals) => {
                    let [sent, received] = &totals[index];
                    let amount = match ops::compare(sent, received)?.is_lt() {
                        true => received,
                        false => sent,
                    };
                    format_str!("{caption}\n{prefix}{}{suffix}", number(amount.clone())?)
                }
                None => Str::from(caption),
            };
            let count = repetitions.entry(label.clone()).or_insert(0);
            let id = identifier(&label, *count);
            *count += 1;
            match paint {
                Value::None => {}
                Value::Color(color) => colors.insert(id.clone(), color.to_hex().into_value()),
                other => colors.insert(id.clone(), other),
            }
            Ok(id)
        }).collect::<HintedStrResult<Vec<_>>>().at(span)?;

        let spacing = match (show, padding) {
            (true, Some(base)) => dict! { "nodePadding" => base + 15.0 },
            _ => Dict::new(),
        };
        let settings = settings + spacing + dict! { "showValues" => false, "nodeColors" => colors };
        let header = frontmatter + dict! { "config" => config + dict! { family => settings } };
        let yaml = yaml::encode(Spanned::new(header.into_value(), span))?;
        let mut csv = Writer::from_writer(format!("---\n{}\n---\n{family}\n", yaml.trim_end()).into_bytes());
        self.edges.iter().try_for_each(|(&[from, to], &amount)| {
            let value = number(amount.into_value()).at(span)?;
            csv.write_record([ids[from].as_str(), ids[to].as_str(), value.as_str()]).map_err(|error| eco_format!("{error}")).at(span)
        })?;
        let bytes = csv.into_inner().map_err(|error| eco_format!("{error}")).at(span)?;
        String::from_utf8(bytes).map(Str::from).map_err(|error| eco_format!("{error}")).at(span)
    }
}

// --- [MERMAID] -------------------------------------------------------------------------

fn number(value: Value) -> HintedStrResult<String> {
    Ok(match value.cast::<DecNum>()? {
        DecNum::Int(number) => number.to_string(),
        DecNum::Float(number) => number.to_string(),
        DecNum::Decimal(number) => number.to_string().replace('−', "-"),
    })
}

fn identifier(label: &str, repetition: usize) -> Str {
    let encoded = label.chars().enumerate().format_with("", |(position, c), write| {
        let width = match position {
            0 => repetition,
            _ => 0,
        };
        match c {
            ' '..='~' if width == 0 && !matches!(c, '#' | '%' | '&' | ';' | '=' | '<' | '>' | '0'..='9') => write(&c),
            _ => write(&format_args!("&#{}{}", "0".repeat(width), u32::from(c))),
        }
    });
    format_str!("{encoded}")
}

// --- [TYPST] ---------------------------------------------------------------------------

#[func]
pub(crate) fn sankey(span: Span, nodes: Dict, transfers: Vec<Array>, frontmatter: Dict) -> SourceResult<Str> {
    let flows = Flows::aggregate(transfers.iter().map(|row| match row.as_slice() {
        [Value::Str(from), Value::Str(to), weight] => Ok(([from, to], weight.clone().cast::<DecNum>()?)),
        _ => Err("expected a source, destination, and amount".into()),
    })).at(span)?;
    flows.encode(span, |id| {
        let pair = nodes.get(id)?.clone().cast::<Array>()?;
        match pair.as_slice() {
            [Value::Str(label), color] => Ok((label.clone(), color.clone())),
            _ => Err(eco_format!("expected a label and color for {id}").into()),
        }
    }, frontmatter)
}
