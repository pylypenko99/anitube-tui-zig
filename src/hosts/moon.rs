//! MOON (moonanime.net): сторінка плеєра містить зашифрований скрипт, а в ньому — закодовані
//! XOR посилання на HLS і субтитри.

use base64::{Engine, engine::general_purpose::STANDARD};
use ureq::Agent;

use super::{Stream, best_quality, playerjs_list};
use crate::site::{Error, Result, USER_AGENT};

/// Без `Accept` і `Accept-Language` Cloudflare перед сайтом і CDN відповідає 400/403.
const ACCEPT: &str = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8";
const LANGUAGE: &str = "uk";

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let mut response = agent
        .get(embed)
        .header("Accept", ACCEPT)
        .header("Accept-Language", LANGUAGE)
        .config()
        .http_status_as_error(false)
        .build()
        .call()?;
    match response.status().as_u16() {
        200 => {}
        404 => return Err(Error("відео видалено з хостингу".to_string())),
        code => return Err(ureq::Error::StatusCode(code).into()),
    }
    let stream = parse(&response.body_mut().read_to_string()?)?;
    Ok(stream
        .header("User-Agent", USER_AGENT)
        .header("Accept-Language", LANGUAGE))
}

fn parse(html: &str) -> Result<Stream> {
    let changed = || Error("змінилася сторінка плеєра".to_string());
    let script = loader(html).ok_or_else(changed)?;
    let (function, key) = key_function(&script).ok_or_else(changed)?;
    let var = |name| js_var(&script, name, function, key);
    let video = var("rawVideo").ok_or_else(changed)?;
    let url = best_quality(&playerjs_list(&video))
        .ok_or_else(|| Error("відео недоступне".to_string()))?;
    let mut stream = Stream::new(url.to_string());
    if let Some(subtitles) = var("rawSubtitle") {
        stream.subtitles = playerjs_list(&subtitles)
            .into_iter()
            .map(|(_, url)| url.to_string())
            .collect();
    }
    Ok(stream)
}

/// Скрипт із завантажувача `atob("<base64>"); var _b = Uint8Array.from(…)`:
/// байт 0 — початковий стан, 1..33 — ключ, далі `x[i] = b[i] ⊕ k[i mod 32] ⊕ стан`,
/// де новий стан = `b[i] + k[i mod 32]`.
fn loader(html: &str) -> Option<String> {
    let mut rest = html;
    while let Some(pos) = rest.find("atob(\"") {
        let after = &rest[pos + "atob(\"".len()..];
        let end = after.find('"')?;
        let (payload, tail) = after.split_at(end);
        rest = tail;
        if !tail.chars().take(80).collect::<String>().contains("Uint8Array.from") {
            continue;
        }
        let bytes = STANDARD.decode(payload).ok()?;
        let (&seed, bytes) = bytes.split_first()?;
        let (key, data) = bytes.split_at_checked(32)?;
        let mut state = seed;
        let script = data
            .iter()
            .zip(key.iter().cycle())
            .map(|(&byte, &k)| {
                let plain = byte ^ k ^ state;
                state = byte.wrapping_add(k);
                plain
            })
            .collect();
        return String::from_utf8(script).ok();
    }
    None
}

/// `function _0xd(e){var k="<ключ>";…}` → назва функції та ключ.
fn key_function(script: &str) -> Option<(&str, &str)> {
    for (pos, _) in script.match_indices("function") {
        let rest = script[pos + "function".len()..].trim_start();
        let name_len = rest
            .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_' || c == '$'))
            .unwrap_or(rest.len());
        let name = &rest[..name_len];
        let Some(body) = rest[name_len..]
            .trim_start()
            .strip_prefix('(')
            .and_then(|r| r.split_once(')'))
            .and_then(|(_, r)| r.trim_start().strip_prefix('{'))
            .and_then(|r| r.trim_start().strip_prefix("var "))
            .and_then(|r| r.trim_start().strip_prefix('k'))
            .and_then(|r| r.trim_start().strip_prefix('='))
            .and_then(|r| r.trim_start().strip_prefix('"'))
        else {
            continue;
        };
        if !name.is_empty() {
            return body.split_once('"').map(|(key, _)| (name, key));
        }
    }
    None
}

/// `var <name> = <function>("<base64>")` (XOR із ключем) або `var <name> = "<рядок>"`.
fn js_var(script: &str, name: &str, function: &str, key: &str) -> Option<String> {
    let declaration = format!("var {name}");
    for (pos, _) in script.match_indices(&declaration) {
        let rest = &script[pos + declaration.len()..];
        let Some(value) = rest.trim_start().strip_prefix('=').map(str::trim_start) else {
            continue;
        };
        if let Some(call) = value.strip_prefix(function) {
            let encoded = call.trim_start().strip_prefix("(\"")?.split('"').next()?;
            return xor_decode(encoded, key);
        }
        if value.starts_with('"') {
            let end = string_end(value)?;
            return serde_json::from_str(&value[..end]).ok();
        }
    }
    None
}

/// Кінець JS-рядка в лапках разом із закривальною лапкою (з урахуванням `\"`).
fn string_end(literal: &str) -> Option<usize> {
    let mut escaped = false;
    for (i, c) in literal.char_indices().skip(1) {
        match c {
            _ if escaped => escaped = false,
            '\\' => escaped = true,
            '"' => return Some(i + 1),
            _ => {}
        }
    }
    None
}

/// base64 → XOR з ключем по колу → UTF-8 (як `decodeURIComponent(escape(r))` у плеєрі).
fn xor_decode(encoded: &str, key: &str) -> Option<String> {
    let key = key.as_bytes();
    if key.is_empty() {
        return None;
    }
    let bytes: Vec<u8> = STANDARD
        .decode(encoded)
        .ok()?
        .iter()
        .zip(key.iter().cycle())
        .map(|(byte, k)| byte ^ k)
        .collect();
    Some(match String::from_utf8(bytes) {
        Ok(text) => text,
        Err(err) => err.into_bytes().into_iter().map(char::from).collect(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embed_gives_hls_url() {
        let stream = parse(include_str!("../../tests/fixtures/moon.html")).unwrap();
        assert_eq!(
            stream.url,
            "https://s.moonanime.net/content/stream/anime/36/oy5xmvaxl4ehp2/hls/video:rh_sub_psyren_s01e01_s1_e1_x_55520/hls:manifest.m3u8?expires=1794255987&b=0af37b1e6e&sig=d08f38c4ef2cc8a2"
        );
        assert!(stream.subtitles.is_empty());
    }

    #[test]
    fn variables_are_decoded_or_read_as_strings() {
        let script = r#"function _0xd(e){var k="ab";return e}
            var rawVideo = _0xd("OlNRWlESPAo=");
            var rawSubtitle = "[Укр]https://x.test/a.vtt";
            var empty = """#;
        let (function, key) = key_function(script).unwrap();
        assert_eq!((function, key), ("_0xd", "ab"));
        assert_eq!(
            js_var(script, "rawVideo", function, key).as_deref(),
            Some("[1080p]h")
        );
        assert_eq!(
            js_var(script, "rawSubtitle", function, key).as_deref(),
            Some("[Укр]https://x.test/a.vtt")
        );
        assert_eq!(js_var(script, "empty", function, key).as_deref(), Some(""));
        assert_eq!(js_var(script, "missing", function, key), None);
    }
}
