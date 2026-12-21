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
    let config_flags =
        r#"rustflags = ["--cfg", "baseline_gen_config", "-Cforce-frame-pointers=yes"]"#;
    let profile_flags =
        r#"rustflags = ["--cfg", "baseline_gen_profile", "-Cforce-frame-pointers=no"]"#;
    match config.rustflags {
        Rustflags::None => {}
        Rustflags::Build => {
            let _ = writeln!(out, "[build]\n{config_flags}\n");
        }
        Rustflags::Target(platform) => {
            if let Some(cfg) = platform.cfg() {
                let _ = writeln!(out, "[target.'{cfg}']\n{config_flags}\n");
            }
        }
    }
    if config.dev_rustflags {
        let _ = writeln!(out, "[profile.dev]\n{profile_flags}\n");
    }
    if config.release_rustflags {
        let _ = writeln!(out, "[profile.release]\n{profile_flags}\n");
    }
    let _ = write!(
        out,
        "[resolver]\nfeature-unification = \"workspace\"\n\n[unstable]\nfeature-unification = true\nprofile-rustflags = true\n"
    );
    out
}
