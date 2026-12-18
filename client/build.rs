// Links the app icon (icon.res, made from icon-256.png) into the .exe.
fn main() {
    let dir = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    println!("cargo:rustc-link-arg-bins={dir}/icon.res");
    println!("cargo:rerun-if-changed=icon.res");
}
