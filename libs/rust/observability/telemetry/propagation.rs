use core::iter;
use std::process::Command;

use opentelemetry::propagation::Injector;

#[derive(Debug)]
pub struct Environment<'command>(pub &'command mut Command);

impl Injector for Environment<'_> {
    fn set(&mut self, key: &str, value: String) {
        let letters = key.chars().map(|letter| match letter {
            'a'..='z' => letter.to_ascii_uppercase(),
            'A'..='Z' | '0'..='9' => letter,
            _ => '_',
        });
        self.0.env(iter::chain(matches!(key.as_bytes(), [] | [b'0'..=b'9', ..]).then_some('_'), letters).collect::<String>(), value);
    }
}
