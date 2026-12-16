//! Runs shared contract scenarios against the public Rust API.
//!
//! Usage: thunderstralloc-contract FILE...
//!
//! `.scn` files are scenarios; `.vectors` files are Fibonacci buddy replay
//! vectors.
#![deny(unsafe_code)]

mod recorder;
mod run;
mod scenario;
mod vectors;

use std::process::ExitCode;

fn main() -> ExitCode {
    let paths: Vec<String> = std::env::args().skip(1).collect();
    if paths.is_empty() {
        eprintln!("usage: thunderstralloc-contract SCENARIO.scn...");
        return ExitCode::from(2);
    }
    let mut failed = 0;
    for path in &paths {
        eprintln!("running {path}");
        let result = std::fs::read_to_string(path)
            .map_err(|e| e.to_string())
            .and_then(|text| {
                if path.ends_with(".vectors") {
                    vectors::run(&text)
                } else {
                    scenario::parse(&text).and_then(|s| run::run(&s))
                }
            });
        match result {
            Ok(()) => println!("ok {path}"),
            Err(e) => {
                println!("FAIL {path}: {e}");
                use std::io::Write;
                let _ = std::io::stdout().flush();
                failed += 1;
            }
        }
    }
    println!("rust: {} passed, {failed} failed", paths.len() - failed);
    if failed == 0 {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
