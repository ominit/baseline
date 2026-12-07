use std::fmt::Write as _;

use crate::workspace::{Config, Rustflags};

pub fn cargo_config(config: &Config) -> String {
    let mut out = String::new();
    if !config.env.is_empty() {
        let _ = writeln!(out, "[env]");
        for var in &config.env {
            if var.force {
                let _ = writeln!(
                    out,
                    "{} = {{ value = \"{}\", force = true }}",
                    var.name, var.value
                );
            } else {
                let _ = writeln!(out, "{} = \"{}\"", var.name, var.value);
            }
        }
        out.push('\n');
    }
    let flags = |cfg: &str| format!("rustflags = [\"--cfg\", \"{cfg}\"]\n\n");
    match config.rustflags {
        Rustflags::None => {}
        Rustflags::Build => {
            let _ = write!(out, "[build]\n{}", flags("baseline_gen_config"));
        }
        Rustflags::Target(platform) => {
            if let Some(cfg) = platform.cfg() {
                let _ = write!(out, "[target.'{cfg}']\n{}", flags("baseline_gen_config"));
            }
        }
    }
    if config.dev_rustflags {
        let _ = write!(out, "[profile.dev]\n{}", flags("baseline_gen_profile"));
    }
    if config.release_rustflags {
        let _ = write!(out, "[profile.release]\n{}", flags("baseline_gen_profile"));
    }
    let _ = write!(
        out,
        "[resolver]\nfeature-unification = \"workspace\"\n\n[unstable]\nfeature-unification = true\nprofile-rustflags = true\n"
    );
    out
}
