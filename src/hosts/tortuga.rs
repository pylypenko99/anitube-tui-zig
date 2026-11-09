//! TRG (tortuga.tw): параметри плеєра `new TortugaCore({file: "…"})` закодовано простим XOR,
//! ключ якого лежить у першому байті значення.

use base64::{
    Engine, alphabet,
    engine::{DecodePaddingMode, GeneralPurpose, GeneralPurposeConfig},
};
use ureq::Agent;

use super::{Stream, page, playerjs_list};
use crate::{
    parse::BASE,
    site::{Error, Result},
};

/// Base64 зі стандартним алфавітом; доповнення `=` може бути, а може й не бути.
const BASE64: GeneralPurpose = GeneralPurpose::new(
    &alphabet::STANDARD,
    GeneralPurposeConfig::new().with_decode_padding_mode(DecodePaddingMode::Indifferent),
);

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    parse(&page(agent, embed, &format!("{BASE}/"))?)
}

fn parse(html: &str) -> Result<Stream> {
    const CORE: &str = "new TortugaCore(";
    if html.contains("File not found") {
        return Err(Error("відео видалено з хостингу".to_string()));
    }
    let Some(start) = html.find(CORE) else {
        return Err(Error("змінилася сторінка плеєра".to_string()));
    };
    let options = string_fields(&html[start + CORE.len()..]);
    let field = |name: &str| {
        options
            .iter()
            .find(|(key, _)| *key == name)
            .and_then(|(_, value)| decode(value))
    };
    let file = field("file")
        .filter(|f| f.starts_with("https://") || f.starts_with("http://"))
        .ok_or_else(|| Error("не вдалося розшифрувати посилання на відео".to_string()))?;
    let mut stream = Stream::new(file);
    if let Some(subtitles) = field("subtitle") {
        stream.subtitles = playerjs_list(&subtitles)
            .into_iter()
            .map(|(_, url)| url.to_string())
            .collect();
    }
    Ok(stream)
}

/// Рядкові поля об'єкта `{key:"value", other:'value', n:1}` по порядку.
fn string_fields(src: &str) -> Vec<(&str, &str)> {
    let mut fields = Vec::new();
    let Some(mut rest) = src.trim_start().strip_prefix('{') else {
        return fields;
    };
    loop {
        rest = rest.trim_start_matches(|c: char| c.is_whitespace() || c == ',');
        let key_len = rest
            .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
            .unwrap_or(rest.len());
        if key_len == 0 {
            return fields;
        }
        let key = &rest[..key_len];
        let Some(value) = rest[key_len..].trim_start().strip_prefix(':') else {
            return fields;
        };
        let value = value.trim_start();
        match value.chars().next() {
            Some(quote @ ('"' | '\'')) => {
                let Some(end) = value[1..].find(quote) else {
                    return fields;
                };
                fields.push((key, &value[1..=end]));
                rest = &value[end + 2..];
            }
            // Числа, true/false тощо — до коми або кінця об'єкта.
            _ => match value.find([',', '}']) {
                Some(end) if value[end..].starts_with(',') => rest = &value[end..],
                _ => return fields,
            },
        }
    }
}

/// `base64(ключ ‖ дані) + "=="`: `текст[i] = дані[i] ⊕ (ключ + 13 + 7·i) mod 256`.
fn decode(value: &str) -> Option<String> {
    let raw = value.strip_suffix("==").unwrap_or(value);
    let bytes = BASE64.decode(raw).ok()?;
    let (&seed, data) = bytes.split_first()?;
    let plain = data
        .iter()
        .enumerate()
        .map(|(i, byte)| byte ^ (usize::from(seed) + 13 + 7 * i) as u8)
        .collect();
    String::from_utf8(plain).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embed_gives_hls_url() {
        let stream = parse(include_str!("../../tests/fixtures/tortuga.html")).unwrap();
        assert_eq!(
            stream.url,
            "https://calypso.tortuga.tw/t/Rujg6xejg4VogXs4FcNjaEMdWTPJRlSlIYxXnV1zDLeDA1mwoAZUuPX6ibNycowZ0blsNzVVcPDngDxWV4A9jT2T0TGnA9rXz38/CnOIHsGV4jXjzY6zJIE0vZY-bIAIuBa08S3Ck1Dy4s2_Q29swo_QqUysM4fts7Ow7xzjq-A9z__FXz3lyd7PjzSHcZA/index.m3u8"
        );
        assert!(stream.subtitles.is_empty());
    }

    #[test]
    fn subtitles_come_with_the_stream() {
        let stream = parse(include_str!("../../tests/fixtures/tortuga_subtitles.html")).unwrap();
        assert!(stream.url.ends_with("/index.m3u8"));
        assert_eq!(
            stream.subtitles,
            ["https://tortuga.tw/player/subtitle/103821_ua.vtt"]
        );
    }

    #[test]
    fn removed_video_is_reported() {
        let err = parse(r#"<center style="color:#31c469">File not found</center>"#).unwrap_err();
        assert_eq!(err.0, "відео видалено з хостингу");
    }

    #[test]
    fn object_fields_are_read_in_order() {
        assert_eq!(
            string_fields(r#"{ id:"v1", n: 3, ok:true, skin:'dark', file:"a,b}" }) rest"#),
            [("id", "v1"), ("skin", "dark"), ("file", "a,b}")]
        );
    }
}
