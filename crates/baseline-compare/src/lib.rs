mod compare;
mod log;
mod unit;

pub use compare::Report;

pub struct Build(Vec<unit::Unit>);

impl Build {
    pub fn parse(text: &str) -> Result<Self, String> {
        unit::units(&log::parse(text)?).map(Self)
    }

    pub fn compare(&self, baseline: &Self) -> Report {
        compare::compare(&self.0, &baseline.0)
    }
}
