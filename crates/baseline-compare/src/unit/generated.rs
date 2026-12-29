#[cfg(test)]
mod tests;

use std::collections::BTreeSet;

use super::{Arg, Command, Sequence, Unit, parse_args, program};

pub(crate) fn check_generated_paths(
    commands: &[Command],
    units: &mut [Unit],
) -> Result<(), String> {
    let mut runs = BTreeSet::new();
    for command in commands {
        if !matches!(program(command), Some("rustc" | "rustdoc")) {
            let out = command
                .env
                .get("OUT_DIR")
                .ok_or_else(|| format!("{} has no OUT_DIR", command.program))?;
            runs.insert((&command.env["CARGO_PKG_NAME"], out));
        }
    }
    let expected: Vec<_> = runs
        .iter()
        .flat_map(|(_, out)| ["fallback", "primary"].map(|dir| format!("native={out}/{dir}")))
        .collect();

    for (command, unit) in commands.iter().zip(units) {
        if program(command) != Some("rustdoc") {
            continue;
        }
        let actual: Vec<_> = parse_args(&command.args)
            .into_iter()
            .filter_map(|arg| match arg {
                Arg::Option(name, value) if name == "-L" && !value.starts_with("dependency=") => {
                    Some(value)
                }
                _ => None,
            })
            .collect();
        if actual != expected {
            let i = actual
                .iter()
                .zip(&expected)
                .take_while(|(a, b)| a == b)
                .count();
            return Err(format!(
                "{}: search path {}: expected {}, got {}",
                unit.key,
                i + 1,
                expected.get(i).map_or("<end>", String::as_str),
                actual.get(i).map_or("<end>", String::as_str),
            ));
        }
        if let Some(paths) = unit.ordered.get_mut(&Sequence::SearchPaths) {
            paths.sort();
        }
    }
    Ok(())
}
