use std::{env, fs, path::PathBuf};

// Template maintenance and the controller must use exactly the same pins.
// Only literal assignments are supported. Never execute a shell at build time.
fn main() {
    println!("cargo:rerun-if-changed=config/pins.zsh");
    let mut constants = String::new();
    for line in include_str!("config/pins.zsh").lines().map(str::trim) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let (key, quoted) = line
            .strip_prefix("typeset -gr EXUVIA_")
            .and_then(|s| s.split_once('='))
            .expect("expected an EXUVIA_ constant in config/pins.zsh");
        let value = quoted
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix('"'))
            .expect("expected a double-quoted pin");
        assert!(
            key.bytes()
                .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == b'_')
        );
        assert!(
            !value.contains(['$', '`', '"', '\\']),
            "{key} must be a literal"
        );
        constants.push_str(&format!("pub const {key}: &str = {value:?};\n"));
    }
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    fs::write(out.join("pins.rs"), constants).unwrap();
}
