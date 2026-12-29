mod compare;
mod log;
mod unit;

pub use compare::Report;

pub struct Build(Vec<unit::Unit>);

impl Build {
    pub fn parse(text: &str) -> Result<Self, String> {
        unit::units(&log::parse(text)?).map(Self)
    }

    pub fn parse_generated(text: &str) -> Result<Self, String> {
        let commands = log::parse(text)?;
        let mut units = unit::units(&commands)?;
        unit::check_generated_paths(&commands, &mut units)?;
        Ok(Self(units))
    }

    pub fn expect_perf_symbols(&mut self) {
        for unit in &mut self.0 {
            if (unit.args.contains("--test") || unit.args.contains("--cfg test"))
                && unit.key.split_whitespace().nth(1) != Some("doctest")
                && let Some(flags) = unit
                    .ordered
                    .get_mut(&unit::Sequence::Codegen("strip".into()))
                && let Some(strip) = flags.first_mut()
                && strip == "-C strip=symbols"
            {
                *strip = "-C strip=debuginfo".into();
            }
        }
    }

    pub fn compare(&self, baseline: &Self) -> Report {
        compare::compare(&self.0, &baseline.0)
    }
}
