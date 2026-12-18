fn main() {
    for p in std::env::args().skip(1) {
        let f = std::fs::File::open(&p).unwrap();
        match exif::Reader::new().read_from_container(&mut std::io::BufReader::new(f)) {
            Ok(e) => for t in [exif::Tag::Make, exif::Tag::Model, exif::Tag::LensMake, exif::Tag::LensModel, exif::Tag::FocalLength, exif::Tag::FNumber, exif::Tag::FocalLengthIn35mmFilm] {
                println!("{p} {t}: {:?}", e.get_field(t, exif::In::PRIMARY).map(|f| f.display_value().to_string()));
            },
            Err(e) => println!("{p}: {e}"),
        }
    }
}
