//! Validation reports every problem, with the path of the offending field,
//! in document order. `tests/validation/<name>.ir.json` must produce exactly
//! the errors in `<name>.errors.txt` (one per line).
//!
//! After an intended change, regenerate with:
//!   UPDATE_GOLDEN=1 cargo test --test validation
//! and review the diff like code.

use std::fmt::Write as _;
use std::path::Path;

use envex_xds::{ir, translate};

#[test]
fn every_problem_is_reported_with_its_path() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/validation");
    let update = std::env::var_os("UPDATE_GOLDEN").is_some();
    let mut checked = 0;
    for entry in std::fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        let Some(stem) = path
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_suffix(".ir.json"))
        else {
            continue;
        };
        let ir = ir::snapshot_from_json(&std::fs::read_to_string(&path).unwrap()).unwrap();
        let errors = translate::translate(&ir).expect_err(stem);
        let mut actual = String::new();
        for e in &errors.0 {
            writeln!(actual, "{}: {}", e.path, e.message).unwrap();
        }
        let expected_path = dir.join(format!("{stem}.errors.txt"));
        if update {
            std::fs::write(&expected_path, &actual).unwrap();
        } else {
            let expected = std::fs::read_to_string(&expected_path)
                .unwrap_or_else(|_| panic!("{stem}: missing {}", expected_path.display()));
            pretty_assertions::assert_eq!(expected, actual, "{stem}");
        }
        checked += 1;
    }
    assert!(checked > 0, "no validation fixtures found");
}
