//! Path filter for the native recorder.
//!
//! Roots and keep-paths are computed in Ruby (`CodeTracer::IgnorePath`) from
//! `RbConfig`, `Gem.path` / `Gem.default_dir`, Bundler, and the recorder's
//! own files. This module compares a TracePoint path with those roots as
//! whole path components and caches the answer, because the check runs on
//! every event.

use std::collections::HashMap;
use std::path::Path;

#[derive(Default)]
pub struct IgnorePathFilter {
    roots: Vec<String>,
    keep: Vec<String>,
    cache: HashMap<String, bool>,
}

impl IgnorePathFilter {
    pub fn configure(&mut self, roots: Vec<String>, keep: Vec<String>) {
        self.roots = roots.into_iter().map(|path| normalize(&path)).collect();
        self.keep = keep.into_iter().map(|path| normalize(&path)).collect();
        self.cache.clear();
    }

    pub fn should_ignore(&mut self, path: &str) -> bool {
        if let Some(cached) = self.cache.get(path) {
            return *cached;
        }
        let ignored = self.decide(path);
        self.cache.insert(path.to_string(), ignored);
        ignored
    }

    fn decide(&self, path: &str) -> bool {
        if path.is_empty() {
            return true;
        }
        if path.starts_with("<internal:") {
            return true;
        }
        // A gem's specification is Ruby that RubyGems evaluates whenever it
        // activates the gem, and it lives in `<gem home>/specifications/`,
        // beside `gems/` rather than inside it. In a per-user gem home
        // (`~/.local/share/gem/ruby/<ver>/`) a gem activated lazily
        // mid-request used to record steps in the gemspec.
        if path.ends_with(".gemspec") {
            return true;
        }

        let forms = path_forms(path);
        if forms
            .iter()
            .any(|form| self.keep.iter().any(|kept| form == kept))
        {
            return false;
        }
        forms
            .iter()
            .any(|form| self.roots.iter().any(|root| under(form, root)))
    }
}

fn path_forms(path: &str) -> Vec<String> {
    let mut forms = vec![normalize(path)];
    let as_path = Path::new(path);
    if let Ok(canonical) = std::fs::canonicalize(as_path) {
        forms.push(normalize(&canonical.to_string_lossy()));
    } else if as_path.is_relative() {
        if let Ok(cwd) = std::env::current_dir() {
            let joined = cwd.join(as_path);
            forms.push(normalize(&joined.to_string_lossy()));
            if let Ok(canonical) = std::fs::canonicalize(&joined) {
                forms.push(normalize(&canonical.to_string_lossy()));
            }
        }
    }
    forms.sort();
    forms.dedup();
    forms
}

fn normalize(path: &str) -> String {
    let replaced = path.replace('\\', "/");
    replaced.trim_end_matches('/').to_string()
}

/// Whole path components: `lib/ruby` matches `lib/ruby/set.rb` and does
/// not match `lib/ruby_scripts/app.rb`.
fn under(path: &str, root: &str) -> bool {
    if path.is_empty() || root.is_empty() {
        return false;
    }
    path == root || path.starts_with(&format!("{root}/"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn component_match_does_not_treat_ruby_scripts_as_stdlib() {
        let mut filter = IgnorePathFilter::default();
        filter.configure(vec!["/opt/ruby/lib/ruby".into()], vec![]);
        assert!(filter.should_ignore("/opt/ruby/lib/ruby/3.4.0/set.rb"));
        assert!(!filter.should_ignore("/home/me/lib/ruby_scripts/app.rb"));
        assert!(!filter.should_ignore("/home/me/my_recorder.rb"));
        assert!(!filter.should_ignore("/home/me/gems/myapp/calc.rb"));
    }

    #[test]
    fn gemspec_and_internal_stay_ignored() {
        let mut filter = IgnorePathFilter::default();
        assert!(filter.should_ignore("<internal:kernel>"));
        assert!(filter.should_ignore("/tmp/share/gem/ruby/3.4.0/specifications/demo-1.0.gemspec"));
    }

    #[test]
    fn program_inside_a_gem_root_is_kept() {
        let mut filter = IgnorePathFilter::default();
        filter.configure(
            vec!["/tmp/gem-home".into()],
            vec!["/tmp/gem-home/gems/demo-1.0/lib/demo.rb".into()],
        );
        assert!(!filter.should_ignore("/tmp/gem-home/gems/demo-1.0/lib/demo.rb"));
        assert!(filter.should_ignore("/tmp/gem-home/gems/other-1.0/lib/other.rb"));
    }
}
