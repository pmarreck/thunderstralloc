//! Links the recorder's static library from the analysis package. The
//! library is never built from source here: this crate sees only the
//! packaged C interface.
fn main() {
    println!("cargo::rerun-if-env-changed=THUNDERSTRALLOC_ANALYSIS_LIB");
    let Ok(dir) = std::env::var("THUNDERSTRALLOC_ANALYSIS_LIB") else {
        panic!(
            "set THUNDERSTRALLOC_ANALYSIS_LIB to the directory holding \
             libthunderstralloc_analysis.a (the analysis package's lib/)"
        );
    };
    println!("cargo::rustc-link-search=native={dir}");
    println!("cargo::rustc-link-lib=static=thunderstralloc_analysis");
}
