#[cfg(test)]
mod tests;

use std::io;

use crate::invalid;

/// One cfg of a target, as `rustc --print cfg` prints it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Cfg {
    Name(String),
    KeyPair(String, String),
}

impl Cfg {
    pub fn parse_line(line: &str) -> io::Result<Self> {
        match line.split_once('=') {
            None => Ok(Cfg::Name(line.to_owned())),
            Some((key, value)) => value
                .strip_prefix('"')
                .and_then(|value| value.strip_suffix('"'))
                .map(|value| Cfg::KeyPair(key.to_owned(), value.to_owned()))
                .ok_or_else(|| invalid(format!("rustc printed the cfg `{line}`"))),
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Expr {
    Bool(bool),
    Cfg(Cfg),
    All(Vec<Expr>),
    Any(Vec<Expr>),
    Not(Box<Expr>),
}

struct Parser<'a> {
    rest: &'a str,
}

impl Parser<'_> {
    fn skip_space(&mut self) {
        self.rest = self.rest.trim_start();
    }

    fn eat(&mut self, text: &str) -> bool {
        self.skip_space();
        match self.rest.strip_prefix(text) {
            Some(rest) => {
                self.rest = rest;
                true
            }
            None => false,
        }
    }

    fn expect(&mut self, text: &str) -> io::Result<()> {
        if self.eat(text) {
            Ok(())
        } else {
            Err(invalid(format!("expected `{text}` at `{}`", self.rest)))
        }
    }

    fn ident(&mut self) -> io::Result<String> {
        self.skip_space();
        let end = self
            .rest
            .find(|char: char| !(char.is_alphanumeric() || char == '_'))
            .unwrap_or(self.rest.len());
        if end == 0 {
            return Err(invalid(format!("expected a name at `{}`", self.rest)));
        }
        let (ident, rest) = self.rest.split_at(end);
        self.rest = rest;
        Ok(ident.to_owned())
    }

    fn string(&mut self) -> io::Result<String> {
        self.expect("\"")?;
        let end = self
            .rest
            .find('"')
            .ok_or_else(|| invalid(format!("unterminated string at `{}`", self.rest)))?;
        let (string, rest) = self.rest.split_at(end);
        self.rest = &rest[1..];
        Ok(string.to_owned())
    }

    fn list(&mut self) -> io::Result<Vec<Expr>> {
        self.expect("(")?;
        let mut exprs = Vec::new();
        while !self.eat(")") {
            exprs.push(self.expr()?);
            if !self.eat(",") {
                self.expect(")")?;
                break;
            }
        }
        Ok(exprs)
    }

    fn expr(&mut self) -> io::Result<Expr> {
        let ident = self.ident()?;
        Ok(match ident.as_str() {
            "true" => Expr::Bool(true),
            "false" => Expr::Bool(false),
            "all" => Expr::All(self.list()?),
            "any" => Expr::Any(self.list()?),
            "not" => {
                let mut exprs = self.list()?;
                if exprs.len() != 1 {
                    return Err(invalid("not() takes one cfg".to_owned()));
                }
                Expr::Not(Box::new(exprs.remove(0)))
            }
            _ if self.eat("=") => Expr::Cfg(Cfg::KeyPair(ident, self.string()?)),
            _ => Expr::Cfg(Cfg::Name(ident)),
        })
    }
}

impl Expr {
    fn matches(&self, cfgs: &[Cfg]) -> bool {
        match self {
            Expr::Bool(value) => *value,
            Expr::Cfg(cfg) => cfgs.contains(cfg),
            Expr::All(exprs) => exprs.iter().all(|expr| expr.matches(cfgs)),
            Expr::Any(exprs) => exprs.iter().any(|expr| expr.matches(cfgs)),
            Expr::Not(expr) => !expr.matches(cfgs),
        }
    }
}

/// Whether `text`, a `cfg(...)` expression, holds for a target with `cfgs`.
pub fn matches(text: &str, cfgs: &[Cfg]) -> io::Result<bool> {
    let mut parser = Parser { rest: text };
    parser.expect("cfg")?;
    let mut exprs = parser.list()?;
    parser.skip_space();
    if exprs.len() != 1 || !parser.rest.is_empty() {
        return Err(invalid(format!("`{text}` isn't a single cfg(...)")));
    }
    Ok(exprs.remove(0).matches(cfgs))
}
