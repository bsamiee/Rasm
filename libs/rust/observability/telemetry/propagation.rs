use core::iter;
use std::process::Command;

use opentelemetry::Context;
use opentelemetry::propagation::{Injector, TextMapPropagator};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Environment<'command>(pub &'command mut Command);

impl Environment<'_> {
    pub fn inject(&mut self, propagator: &dyn TextMapPropagator, context: &Context) {
        propagator.fields().for_each(|key| {
            self.0.env_remove(variable(key));
        });
        propagator.inject_context(context, self);
    }
}

impl Injector for Environment<'_> {
    fn set(&mut self, key: &str, value: String) { self.0.env(variable(key), value); }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn variable(key: &str) -> String {
    let letters = key.chars().map(|letter| match letter {
        'a'..='z' => letter.to_ascii_uppercase(),
        'A'..='Z' | '0'..='9' => letter,
        _ => '_',
    });
    iter::chain(matches!(key.as_bytes(), [] | [b'0'..=b'9', ..]).then_some('_'), letters).collect()
}
