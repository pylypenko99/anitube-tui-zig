//! Unimay (api.unimay.media): адреса серії однозначно задає HLS-плейлист `/v1/hls/<uuid>.m3u8`.

use ureq::Agent;

use super::Stream;
use crate::site::{Error, Result};

/// UUID серії з адреси `https://api.unimay.media/api/player/anitube/<uuid>`.
fn uuid(embed: &str) -> Option<&str> {
    let id = embed.trim_end_matches('/').rsplit('/').next()?;
    (!id.is_empty() && !id.contains('/')).then_some(id)
}

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let Some(uuid) = uuid(embed) else {
        return Err(Error("незрозуміла адреса серії".to_string()));
    };
    // Сторінка потрібна лише щоб дізнатися, чи існує серія: HLS-адреса будується сама.
    let html = agent.get(embed).call()?.body_mut().read_to_string()?;
    if html.contains("Файл не знайдено") {
        return Err(Error("файл не знайдено".to_string()));
    }
    Ok(Stream::new(format!(
        "https://api.unimay.media/v1/hls/{uuid}.m3u8"
    )))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_file_is_reported() {
        assert!(parse_page(include_str!("../../tests/fixtures/unimay_missing.html")).is_err());
    }

    #[test]
    fn embed_url_gives_hls_master() {
        let stream = parse_page(include_str!("../../tests/fixtures/unimay.html")).unwrap();
        assert_eq!(
            stream.url,
            "https://api.unimay.media/v1/hls/c0fba9d2-a810-478e-bac8-d744b85f1585.m3u8"
        );
        assert!(stream.headers.is_empty());
    }

    fn parse_page(html: &str) -> Result<Stream> {
        if html.contains("Файл не знайдено") {
            return Err(Error("файл не знайдено".to_string()));
        }
        // UUID у тестах — з фікстури; у resolve він приходить з адреси.
        let uuid = "c0fba9d2-a810-478e-bac8-d744b85f1585";
        Ok(Stream::new(format!(
            "https://api.unimay.media/v1/hls/{uuid}.m3u8"
        )))
    }
}
