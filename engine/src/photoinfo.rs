//! Shooting info of a photo file (EXIF): camera, lens, exposure, date, GPS, size.
//! Cheap: only reads the metadata, never decodes the pixels (except to find the size of
//! a file without EXIF dimensions, which reads just the header).

use std::path::Path;

use serde::Serialize;

#[derive(Serialize, Default, Debug)]
pub struct PhotoInfo {
    pub file_name: String,
    pub file_size: u64,
    pub format: String,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub make: Option<String>,
    pub model: Option<String>,
    pub lens: Option<String>,
    pub focal_mm: Option<f64>,
    pub focal35_mm: Option<u32>,
    pub f_number: Option<f64>,
    /// Seconds.
    pub exposure_s: Option<f64>,
    pub iso: Option<u32>,
    /// EV.
    pub exposure_bias: Option<f64>,
    pub exposure_program: Option<String>,
    pub exposure_mode: Option<String>,
    pub metering: Option<String>,
    pub flash: Option<String>,
    pub white_balance: Option<String>,
    pub light_source: Option<String>,
    pub scene: Option<String>,
    pub subject_distance_m: Option<f64>,
    /// "YYYY:MM:DD HH:MM:SS" as stored in the file.
    pub date_time: Option<String>,
    pub offset: Option<String>,
    pub orientation: Option<u32>,
    pub color_space: Option<String>,
    pub software: Option<String>,
    pub artist: Option<String>,
    pub copyright: Option<String>,
    pub body_serial: Option<String>,
    pub gps_lat: Option<f64>,
    pub gps_lon: Option<f64>,
    pub gps_alt_m: Option<f64>,
}

fn clean(s: String) -> Option<String> {
    let s = s.trim().trim_matches('"').trim().to_string();
    (!s.is_empty()).then_some(s)
}

pub fn read(path: &Path) -> PhotoInfo {
    let mut info = PhotoInfo {
        file_name: path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
        file_size: std::fs::metadata(path).map(|m| m.len()).unwrap_or(0),
        format: path.extension().map(|e| e.to_string_lossy().to_uppercase()).unwrap_or_default(),
        ..Default::default()
    };
    if let Some(ex) = std::fs::File::open(path)
        .ok()
        .and_then(|f| exif::Reader::new().read_from_container(&mut std::io::BufReader::new(f)).ok())
    {
        fill(&mut info, &ex);
    }
    if info.width.is_none() && !crate::io::is_raw(path) {
        if let Ok((w, h)) = image::image_dimensions(path) {
            info.width = Some(w);
            info.height = Some(h);
        }
    }
    info
}

fn fill(info: &mut PhotoInfo, ex: &exif::Exif) {
    use exif::{In, Tag, Value};
    let field = |t: Tag| ex.get_field(t, In::PRIMARY);
    let text = |t: Tag| -> Option<String> {
        match &field(t)?.value {
            Value::Ascii(v) => clean(v.iter().map(|s| String::from_utf8_lossy(s).into_owned()).collect::<Vec<_>>().join(" ")),
            _ => clean(field(t)?.display_value().to_string()),
        }
    };
    let num = |t: Tag| -> Option<f64> {
        let v = match &field(t)?.value {
            Value::Rational(v) => v.first().map(|r| r.to_f64()),
            Value::SRational(v) => v.first().map(|r| r.to_f64()),
            Value::Short(v) => v.first().map(|&x| x as f64),
            Value::Long(v) => v.first().map(|&x| x as f64),
            Value::Float(v) => v.first().map(|&x| x as f64),
            Value::Double(v) => v.first().copied(),
            _ => None,
        }?;
        v.is_finite().then_some(v)
    };
    let uint = |t: Tag| field(t).and_then(|f| f.value.get_uint(0));

    info.make = text(Tag::Make);
    info.model = text(Tag::Model);
    // Many cameras repeat the maker in the model ("Canon EOS R5"): keep it once.
    if let (Some(mk), Some(md)) = (&info.make, &info.model) {
        let first = mk.split_whitespace().next().unwrap_or("").to_lowercase();
        if !first.is_empty() && md.to_lowercase().starts_with(&first) {
            info.make = None;
        }
    }
    info.lens = text(Tag::LensModel);
    info.focal_mm = num(Tag::FocalLength).filter(|v| *v > 0.0);
    info.focal35_mm = uint(Tag::FocalLengthIn35mmFilm).filter(|v| *v > 0);
    info.f_number = num(Tag::FNumber).filter(|v| *v > 0.0).or_else(|| {
        num(Tag::ApertureValue).map(|av| 2f64.powf(av / 2.0)).filter(|v| *v > 0.0)
    });
    info.exposure_s = num(Tag::ExposureTime).filter(|v| *v > 0.0).or_else(|| {
        num(Tag::ShutterSpeedValue).map(|tv| 2f64.powf(-tv)).filter(|v| *v > 0.0)
    });
    info.iso = uint(Tag::PhotographicSensitivity)
        .or_else(|| uint(Tag::ISOSpeed))
        .or_else(|| uint(Tag::RecommendedExposureIndex))
        .filter(|v| *v > 0);
    info.exposure_bias = num(Tag::ExposureBiasValue);
    info.exposure_program = uint(Tag::ExposureProgram).and_then(|v| {
        Some(match v {
            1 => "수동 (M)",
            2 => "프로그램 (P)",
            3 => "조리개 우선 (A)",
            4 => "셔터 우선 (S)",
            5 => "크리에이티브",
            6 => "액션",
            7 => "인물",
            8 => "풍경",
            _ => return None,
        }.to_string())
    });
    info.exposure_mode = uint(Tag::ExposureMode).and_then(|v| {
        Some(match v { 0 => "자동 노출", 1 => "수동 노출", 2 => "자동 브라케팅", _ => return None }.to_string())
    });
    info.metering = uint(Tag::MeteringMode).and_then(|v| {
        Some(match v {
            1 => "평균",
            2 => "중앙 중점",
            3 => "스팟",
            4 => "멀티 스팟",
            5 => "평가 (멀티)",
            6 => "부분",
            _ => return None,
        }.to_string())
    });
    info.flash = uint(Tag::Flash).map(|v| {
        if v & 0x20 != 0 { "플래시 없음".to_string() }
        else if v & 1 == 1 { "발광".to_string() }
        else { "발광 안 함".to_string() }
    });
    info.white_balance = uint(Tag::WhiteBalance).and_then(|v| {
        Some(match v { 0 => "자동", 1 => "수동", _ => return None }.to_string())
    });
    info.light_source = uint(Tag::LightSource).and_then(|v| {
        Some(match v {
            1 | 13 => "주광",
            2 | 14 | 15 | 16 => "형광등",
            3 => "텅스텐 (백열등)",
            4 => "플래시",
            9 => "맑음",
            10 => "흐림",
            11 => "그늘",
            12 => "주광 형광등",
            17..=22 => "표준광",
            24 => "스튜디오 텅스텐",
            _ => return None,
        }.to_string())
    });
    info.scene = uint(Tag::SceneCaptureType).and_then(|v| {
        Some(match v { 1 => "풍경", 2 => "인물", 3 => "야경", _ => return None }.to_string())
    });
    info.subject_distance_m = num(Tag::SubjectDistance).filter(|v| *v > 0.0 && *v < 1e6);
    info.date_time = text(Tag::DateTimeOriginal).or_else(|| text(Tag::DateTime));
    info.offset = text(Tag::OffsetTimeOriginal).or_else(|| text(Tag::OffsetTime));
    info.orientation = uint(Tag::Orientation);
    info.color_space = uint(Tag::ColorSpace).map(|v| match v { 1 => "sRGB".into(), 0xFFFF => "Adobe RGB / 기타".into(), _ => "기타".into() });
    info.software = text(Tag::Software);
    info.artist = text(Tag::Artist);
    info.copyright = text(Tag::Copyright);
    info.body_serial = text(Tag::BodySerialNumber);

    // Pixel size: EXIF image size, or the main image of a TIFF-based RAW.
    let w = uint(Tag::PixelXDimension).or_else(|| uint(Tag::ImageWidth));
    let h = uint(Tag::PixelYDimension).or_else(|| uint(Tag::ImageLength));
    if let (Some(w), Some(h)) = (w, h) {
        if w > 1 && h > 1 {
            info.width = Some(w);
            info.height = Some(h);
        }
    }

    let deg = |tag: Tag, rtag: Tag, neg: u8| -> Option<f64> {
        let v = match &field(tag)?.value {
            Value::Rational(r) if r.len() >= 3 => r[0].to_f64() + r[1].to_f64() / 60.0 + r[2].to_f64() / 3600.0,
            _ => return None,
        };
        let sign = match field(rtag).map(|f| &f.value) {
            Some(Value::Ascii(a)) if a.first().and_then(|s| s.first()) == Some(&neg) => -1.0,
            _ => 1.0,
        };
        v.is_finite().then_some(v * sign)
    };
    info.gps_lat = deg(Tag::GPSLatitude, Tag::GPSLatitudeRef, b'S');
    info.gps_lon = deg(Tag::GPSLongitude, Tag::GPSLongitudeRef, b'W');
    if info.gps_lat.is_none() || info.gps_lon.is_none() || (info.gps_lat == Some(0.0) && info.gps_lon == Some(0.0)) {
        info.gps_lat = None;
        info.gps_lon = None;
    } else {
        info.gps_alt_m = num(Tag::GPSAltitude).map(|a| if uint(Tag::GPSAltitudeRef) == Some(1) { -a } else { a });
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn reads_file_without_exif() {
        let p = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../samples/coffee.png");
        let i = super::read(&p);
        assert_eq!(i.format, "PNG");
        assert!(i.width.is_some() && i.file_size > 0);
        assert!(serde_json::to_string(&i).unwrap().contains("\"iso\":null"));
    }
}
