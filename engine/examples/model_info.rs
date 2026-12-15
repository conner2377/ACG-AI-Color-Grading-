//! Print a model's inputs and outputs: cargo run --example model_info -- file.onnx
fn main() {
    let env = ort::init().with_name("info").build().unwrap();
    for p in std::env::args().skip(1) {
        let s = ort::session::Session::builder(&env).unwrap().commit_from_file(&p).unwrap();
        println!("{p}");
        for i in s.inputs() { println!("  in  {} {:?}", i.name(), i.dtype()); }
        for o in s.outputs() { println!("  out {} {:?}", o.name(), o.dtype()); }
    }
}
