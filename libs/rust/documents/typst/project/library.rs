use std::sync::Arc;

use typst::Library;
use typst::foundations::{Binding, Dict, IntoValue, Module, NativeElement as _, Scope, Value, sys};
use typst_utils::LazyHash;

use crate::Project;
use crate::layout::partition::PaginateElem;

impl<F> Project<F> {
    pub fn revise_scope<R>(&mut self, edit: impl FnOnce(&mut Scope) -> R) -> R {
        revise(&mut **Arc::make_mut(&mut self.library), edit, |_| {})
    }

    pub fn set_inputs(&mut self, inputs: Dict) { self.set_system("inputs", inputs); }

    pub(crate) fn set_system(&mut self, name: &'static str, value: impl IntoValue) {
        let binding = Binding::detached(value);
        let install = |scope: &mut Scope| bind_system(scope, name, binding.clone());
        revise(&mut **Arc::make_mut(&mut self.library), install, install);
    }

}

fn revise<R>(library: &mut Library, edit: impl FnOnce(&mut Scope) -> R, independent: impl FnOnce(&mut Scope)) -> R {
        match library.std.read() {
            Value::Module(standard) if *standard == library.global => {
                let result = edit(library.global.scope_mut());
                _ = edit_module(&mut library.std, |module| module.clone_from(&library.global));
                result
            }
            _ => {
                _ = edit_module(&mut library.std, |module| independent(module.scope_mut()));
                edit(library.global.scope_mut())
            }
        }
    }

pub(super) fn extend(mut library: Library) -> Arc<LazyHash<Library>> {
    let install = |scope: &mut Scope| {
        bind_system(scope, PaginateElem::ELEM.name(), Binding::detached(PaginateElem::ELEM));
        #[cfg(feature = "diagrams")]
        {
            use typst::foundations::NativeFunc as _;
            use crate::diagrams::{flows::sankey, geometry::shoal};

            bind_system(scope, shoal::data().name, Binding::detached(shoal::func()));
            bind_system(scope, sankey::data().name, Binding::detached(sankey::func()));
        }
    };
    revise(&mut library, install, install);
    Arc::new(library.into())
}

fn bind_system(scope: &mut Scope, name: &'static str, binding: Binding) {
    let bind = |system: &mut Module| {
        system.scope_mut().bind(name.into(), binding.clone());
    };
    scope.get_mut("sys").and_then(|system| edit_module(system, bind)).unwrap_or_else(|| {
        let mut system = sys::module(Dict::new());
        bind(&mut system);
        scope.bind("sys".into(), Binding::detached(system));
    });
}

fn edit_module(binding: &mut Binding, edit: impl FnOnce(&mut Module)) -> Option<()> {
    match binding.write() {
        Ok(Value::Module(module)) => edit(module),
        Ok(_) => return None,
        Err(_) => {
            let Value::Module(mut module) = binding.read().clone() else { return None };
            edit(&mut module);
            *binding = Binding::new(module, binding.span());
        }
    }
    Some(())
}

