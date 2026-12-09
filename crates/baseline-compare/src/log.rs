#[cfg(test)]
mod tests;

use std::collections::BTreeMap;

/// A process cargo ran, as `cargo -vv` prints it.
#[derive(Debug, PartialEq, Eq)]
pub struct Command {
    pub env: BTreeMap<String, String>,
    pub program: String,
    pub args: Vec<String>,
}

const MARKER: &str = "Running `";

/// The processes a `cargo -vv` log shows cargo running, in order.
pub fn parse(text: &str) -> Result<Vec<Command>, String> {
    let mut commands = Vec::new();
    let mut rest = text;
    while let Some(start) = rest.find(MARKER) {
        let line_start = rest[..start].rfind('\n').map_or(0, |index| index + 1);
        let after = &rest[start + MARKER.len()..];
        if !rest[line_start..start].chars().all(char::is_whitespace) {
            rest = after;
            continue;
        }
        let end = closing_backtick(after).ok_or_else(|| {
            format!(
                "no closing backtick that ends a command after {}",
                excerpt(after)
            )
        })?;
        commands.push(command(&after[..end])?);
        rest = &after[end + 1..];
    }
    Ok(commands)
}

/// The backtick that ends a command: the first at the end of a line after which what came before
/// splits into words, since a quoted value can have a backtick at the end of one of its lines.
fn closing_backtick(text: &str) -> Option<usize> {
    text.match_indices('`')
        .map(|(index, _)| index)
        .find(|&index| {
            matches!(text[index + 1..].chars().next(), None | Some('\n' | '\r'))
                && shlex::split(&text[..index]).is_some()
        })
}

fn command(text: &str) -> Result<Command, String> {
    let words = shlex::split(text).ok_or_else(|| format!("can't split {}", excerpt(text)))?;
    let mut words = words.into_iter();
    let mut env = BTreeMap::new();
    for word in words.by_ref() {
        match word.split_once('=') {
            Some((name, value)) if is_env_name(name) => {
                env.insert(name.to_owned(), value.to_owned());
            }
            _ => {
                return Ok(Command {
                    env,
                    program: word,
                    args: words.collect(),
                });
            }
        }
    }
    Err(format!("no program in {}", excerpt(text)))
}

fn is_env_name(name: &str) -> bool {
    let mut chars = name.chars();
    chars
        .next()
        .is_some_and(|first| first == '_' || first.is_ascii_alphabetic())
        && chars.all(|char| matches!(char, '_' | '-') || char.is_ascii_alphanumeric())
}

fn excerpt(text: &str) -> String {
    let line = text.lines().next().unwrap_or_default();
    let cut: String = line.chars().take(120).collect();
    if cut.len() < line.len() {
        format!("`{cut}...`")
    } else {
        format!("`{cut}`")
    }
}
