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
        let (end, words) = split_command(after).ok_or_else(|| {
            format!(
                "no closing backtick that ends a command after {}",
                excerpt(after)
            )
        })?;
        commands.push(command(&after[..end], words)?);
        rest = &after[end + 1..];
    }
    Ok(commands)
}

/// The backtick that ends a command: the first at the end of a line after which what came before
/// splits into words, since a quoted value can have a backtick at the end of one of its lines.
fn split_command(text: &str) -> Option<(usize, Vec<String>)> {
    text.match_indices('`').find_map(|(index, _)| {
        if matches!(text[index + 1..].chars().next(), None | Some('\n' | '\r')) {
            shlex::split(&text[..index]).map(|words| (index, words))
        } else {
            None
        }
    })
}

fn command(text: &str, words: Vec<String>) -> Result<Command, String> {
    let mut words = words.into_iter();
    let mut env = BTreeMap::new();
    for word in words.by_ref() {
        match word.split_once('=') {
            Some((name, value)) if !name.is_empty() && !name.contains(['/', '\\']) => {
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

fn excerpt(text: &str) -> String {
    let line = text.lines().next().unwrap_or_default();
    let cut: String = line.chars().take(120).collect();
    if cut.len() < line.len() {
        format!("`{cut}...`")
    } else {
        format!("`{cut}`")
    }
}
