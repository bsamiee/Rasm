use std::sync::Arc;

use typst::Library;
use typst::foundations::{Binding, Dict, Module, Scope, Value, sys};
use typst_utils::LazyHash;

#[cfg(feature = "diagrams")]
use crate::diagrams::flows::sankey;
use crate::figures::network::layout::{route, shoal};
use crate::layout::partition::pagination::PaginateElem;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn system(library: &mut Library, edit: impl Fn(&mut Scope)) {
    let install = |scope: &mut Scope| {
        let apply = |module: &mut Module| edit(module.scope_mut());
        scope.get_mut("sys").and_then(|binding| edit_module(binding, apply)).unwrap_or_else(|| {
            let mut module = sys::module(Dict::new());
            apply(&mut module);
            scope.bind("sys".into(), Binding::detached(module));
        });
    };
    revise(library, install, |module| install(module.scope_mut()));
}

pub(super) fn revise<R>(library: &mut Library, edit: impl FnOnce(&mut Scope) -> R, independent: impl FnOnce(&mut Module)) -> R {
    let shared = matches!(library.std.read(), Value::Module(standard) if *standard == library.global);
    let result = edit(library.global.scope_mut());
    let standard = shared.then_some(&library.global);
    _ = edit_module(&mut library.std, |module| match standard {
        Some(global) => module.clone_from(global),
        None => independent(module),
    });
    result
}

fn edit_module(binding: &mut Binding, edit: impl FnOnce(&mut Module)) -> Option<()> {
    match binding.write() {
        Ok(Value::Module(module)) => {
            edit(module);
            Some(())
        }
        Ok(_) => None,
        Err(_) => match binding.read() {
            Value::Module(current) => {
                let mut module = current.clone();
                edit(&mut module);
                *binding = Binding::new(module, binding.span());
                Some(())
            }
            _ => None,
        },
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn extend(mut library: Library) -> Arc<LazyHash<Library>> {
    let mut extensions = Scope::new();
    extensions.define_elem::<PaginateElem>();
    extensions.define_func::<shoal>();
    extensions.define_func::<route>();
    #[cfg(feature = "diagrams")]
    extensions.define_func::<sankey>();
    system(&mut library, |scope| {
        extensions.iter().for_each(|(name, binding)| {
            scope.bind(name.clone(), binding.clone());
        });
    });
    Arc::new(library.into())
}
