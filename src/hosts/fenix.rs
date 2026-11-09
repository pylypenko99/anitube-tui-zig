//! FENIX (fenixplay.xyz): сторінка плеєра віддає токени, а API — HLS-плейлисти серії,
//! окремий для кожної озвучки.

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde_json::Value;
use ureq::Agent;

use super::Stream;
use crate::{
    parse::BASE,
    site::{Error, Result},
};

const SITE: &str = "https://fenixplay.xyz";

/// Що зашито в адресу `/vod/<base64url JSON>.<підпис>`: серія, видання й озвучка.
#[derive(Debug, PartialEq, Eq)]
struct Claims {
    episode: u64,
    edition: String,
    label: Option<String>,
}

fn claims(embed: &str) -> Option<Claims> {
    let payload = embed.split_once("/vod/")?.1.split(['.', '?', '#']).next()?;
    let json: Value = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(payload).ok()?).ok()?;
    Some(Claims {
        episode: json["e"].as_u64()?,
        edition: json["v"].as_str().unwrap_or("tv").to_lowercase(),
        label: json["l"].as_str().map(str::to_string),
    })
}

/// Токени зі сторінки плеєра: доступ до медіа і до API серій.
#[derive(Debug, PartialEq, Eq)]
struct Access {
    media_origin: String,
    media_token: String,
    slug: String,
    playback_token: String,
}

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let Some(claims) = claims(embed) else {
        return Err(Error("незрозуміла адреса серії".to_string()));
    };
    let html = agent
        .get(embed)
        .header("Referer", format!("{BASE}/"))
        .call()?
        .body_mut()
        .read_to_string()?;
    let access = access(&html).ok_or_else(|| Error("змінилася сторінка плеєра".to_string()))?;
    // Токен API прив'язаний до User-Agent, тож запит іде тим самим агентом.
    let mut response = agent
        .get(format!(
            "{SITE}/api/playback/{}/episodes/{}/{}",
            access.slug, claims.edition, claims.episode
        ))
        .header("X-Fenix-Playback", &access.playback_token)
        .config()
        .http_status_as_error(false)
        .build()
        .call()?;
    match response.status().as_u16() {
        200 => {}
        403 => return Err(Error("плеєр не дав доступу до серії, спробуйте ще раз".to_string())),
        429 => {
            return Err(Error(
                "плеєр обмежив кількість серій, зачекайте кілька хвилин".to_string(),
            ));
        }
        code => return Err(ureq::Error::StatusCode(code).into()),
    }
    let episode: Value = serde_json::from_str(&response.body_mut().read_to_string()?)
        .map_err(|e| Error(format!("незрозуміла відповідь плеєра: {e}")))?;
    stream(&episode["episode"], claims.label.as_deref(), &access)
        .ok_or_else(|| Error("у серії немає відео".to_string()))
}

/// `window.FENIX_MEDIA_ACCESS = {origin, token}` і `window.FENIX_PLAYLIST = {slug, playback}`.
fn access(html: &str) -> Option<Access> {
    let media = inline_json(html, "window.FENIX_MEDIA_ACCESS")?;
    let playlist = inline_json(html, "window.FENIX_PLAYLIST")?;
    let playback = &playlist["playback"];
    if playback["version"].as_u64() != Some(1) {
        return None;
    }
    Some(Access {
        media_origin: media["origin"].as_str()?.trim_end_matches('/').to_string(),
        media_token: media["token"].as_str()?.to_string(),
        slug: playlist["slug"].as_str()?.to_string(),
        playback_token: playback["token"].as_str()?.to_string(),
    })
}

/// JSON-значення присвоєння `<name> = {…};` у скрипті сторінки.
fn inline_json(html: &str, name: &str) -> Option<Value> {
    html.match_indices(name).find_map(|(pos, _)| {
        let value = html[pos + name.len()..].trim_start().strip_prefix('=')?;
        serde_json::Deserializer::from_str(value)
            .into_iter::<Value>()
            .next()?
            .ok()
    })
}

/// Доріжка потрібної озвучки (або як у плеєрі: українська озвучка, будь-яка українська,
/// будь-яка озвучка, перша) і субтитри до неї.
fn stream(episode: &Value, label: Option<&str>, access: &Access) -> Option<Stream> {
    let tracks = episode["tracks"].as_array().map_or(&[][..], Vec::as_slice);
    let ukrainian = |t: &&Value| matches!(t["language"].as_str(), Some("uk" | "ukr" | "ua"));
    let dub = |t: &&Value| t["track_type"].as_str().is_some_and(|k| k.contains("dub"));
    let track = label
        .and_then(|label| tracks.iter().find(|t| t["label"].as_str() == Some(label)))
        .or_else(|| tracks.iter().find(|t| ukrainian(t) && dub(t)))
        .or_else(|| tracks.iter().find(ukrainian))
        .or_else(|| tracks.iter().find(dub))
        .or_else(|| tracks.first());
    let url = track
        .and_then(|t| t["hls_url"].as_str())
        .or_else(|| episode["hls_master_url"].as_str())?;
    let mut stream = Stream::new(authorize(url, access));
    if let Some(subtitle) = subtitle(episode, track)
        && let Some(url) = subtitle["url"].as_str()
    {
        stream.subtitles = vec![authorize(url, access)];
        stream.subtitle_delay_ms = subtitle["offset_ms"].as_i64().unwrap_or(0);
    }
    Some(stream)
}

/// До оригінальної доріжки — повні субтитри (українські, якщо є), до озвучки — лише
/// українські написи тієї ж студії.
fn subtitle<'a>(episode: &'a Value, track: Option<&Value>) -> Option<&'a Value> {
    let subtitles = episode["subtitles"].as_array()?;
    let ukrainian = |s: &&Value| s["language"].as_str() == Some("uk");
    let kind = |s: &&Value, kind: &str| s["kind"].as_str() == Some(kind);
    let dubbed = track.is_some_and(|t| t["language"].as_str() == Some("uk"));
    if dubbed {
        let studio = track.and_then(|t| t["label"].as_str());
        return subtitles.iter().find(|s| {
            ukrainian(s) && kind(s, "signs") && s["voice_studio_name"].as_str() == studio
        });
    }
    let full = || subtitles.iter().filter(|s| kind(s, "full"));
    full()
        .find(|s| ukrainian(s) && s["is_default"].as_bool() == Some(true))
        .or_else(|| full().find(ukrainian))
        .or_else(|| full().next())
}

/// Як `authorizedMediaUrl()` у плеєрі: `token=` лише для адрес на сервері медіа.
fn authorize(url: &str, access: &Access) -> String {
    let on_origin = url
        .strip_prefix(&access.media_origin)
        .is_some_and(|rest| rest.starts_with('/'));
    if !on_origin {
        return url.to_string();
    }
    let separator = if url.contains('?') { '&' } else { '?' };
    format!("{url}{separator}token={}", access.media_token)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn access() -> Access {
        Access {
            media_origin: "https://media.fenixplay.xyz".into(),
            media_token: "JWT".into(),
            slug: "ranma-1-2-sezon-3".into(),
            playback_token: "PB".into(),
        }
    }

    fn episode() -> Value {
        let detail: Value =
            serde_json::from_str(include_str!("../../tests/fixtures/fenix_episode.json")).unwrap();
        detail["episode"].clone()
    }

    #[test]
    fn embed_url_carries_episode_and_dub() {
        assert_eq!(
            claims(
                "https://fenixplay.xyz/vod/eyJ0Ijoidm9kIiwicyI6ImJhaHJ5YW5hLW1hc2thIiwiZSI6MSwidiI6InR2IiwibCI6Ilx1MDQxZVx1MDQ0MFx1MDQzOFx1MDQzM1x1MDQ1Nlx1MDQzZFx1MDQzMFx1MDQzYiJ9.YEBJE2R8KV0UqsHmg-6MdFkMapFICszzwgbBcDTFVHQ"
            ),
            Some(Claims {
                episode: 1,
                edition: "tv".into(),
                label: Some("Оригінал".into())
            })
        );
        assert_eq!(claims("https://fenixplay.xyz/vod/not-base64.sig"), None);
    }

    #[test]
    fn page_gives_tokens() {
        let access = access_of_fixture();
        assert_eq!(access.media_origin, "https://media.fenixplay.xyz");
        assert_eq!(access.slug, "krislo-tank");
        assert!(access.media_token.starts_with("eyJ"));
        assert!(access.playback_token.starts_with("eyJ"));
    }

    fn access_of_fixture() -> Access {
        super::access(include_str!("../../tests/fixtures/fenix.html")).unwrap()
    }

    #[test]
    fn requested_dub_gets_its_master_and_token() {
        let stream = stream(&episode(), Some("FanVoxUa"), &access()).unwrap();
        assert!(stream.url.contains("/ep001/audio/8cc303e4b7eb40fa8f84469111ae4117_stream_1/"));
        assert!(stream.url.ends_with("&token=JWT"));
        // Написів від FanVoxUa немає, а повні субтитри до озвучки не потрібні.
        assert!(stream.subtitles.is_empty());
    }

    #[test]
    fn dub_gets_its_studio_signs() {
        let stream = stream(&episode(), Some("Clan Kaizoku"), &access()).unwrap();
        assert_eq!(stream.subtitles.len(), 1);
        assert!(stream.subtitles[0].contains("/01_uk.vtt?"));
        assert!(stream.subtitles[0].ends_with("&token=JWT"));
        assert_eq!(stream.subtitle_delay_ms, 66);
    }

    #[test]
    fn original_audio_gets_default_ukrainian_subtitles() {
        let stream = stream(&episode(), Some("Оригінал"), &access()).unwrap();
        assert!(stream.url.contains("/ep001/releases/"));
        assert_eq!(stream.subtitles.len(), 1);
        assert!(stream.subtitles[0].contains("import_33348ca1-be03-45ad-95cf-4b35aece893b/subtitles/00_uk.vtt"));
        assert_eq!(stream.subtitle_delay_ms, 66);
    }

    #[test]
    fn missing_dub_falls_back_to_ukrainian_dub() {
        let stream = stream(&episode(), Some("Немає такої"), &access()).unwrap();
        assert!(stream.url.contains("/ep001/audio/6a03de0e14dc4529889e47e7669505cc_stream_1/"));
    }

    #[test]
    fn token_is_added_only_on_media_origin() {
        let access = access();
        assert_eq!(
            authorize("https://media.fenixplay.xyz/a/master.m3u8", &access),
            "https://media.fenixplay.xyz/a/master.m3u8?token=JWT"
        );
        assert_eq!(
            authorize("https://media.fenixplay.xyz.evil/a.m3u8", &access),
            "https://media.fenixplay.xyz.evil/a.m3u8"
        );
        assert_eq!(
            authorize("https://fenixmedia-backup.b-cdn.net/a.m3u8?v=1", &access),
            "https://fenixmedia-backup.b-cdn.net/a.m3u8?v=1"
        );
    }
}
