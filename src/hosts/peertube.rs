//! PeerTube, будь-який інстанс: REST `/api/v1/videos/<id>` дає HLS-майстер, з якого
//! береться найкращий варіант (і окрема аудіодоріжка, якщо інстанс її відділив).

use serde_json::Value;
use ureq::Agent;

use super::Stream;
use crate::site::{Error, Result};

/// `/videos/embed/<id>` або `/videos/watch/<id>`.
pub fn video(url: &str) -> Option<(&str, &str)> {
    let (scheme, rest) = url.split_once("://")?;
    let path_start = rest.find('/')?;
    let origin = &url[..scheme.len() + 3 + path_start];
    let path = rest[path_start..].split(['?', '#']).next()?;
    let id = ["/videos/embed/", "/videos/watch/"]
        .iter()
        .find_map(|prefix| path.strip_prefix(prefix))?
        .trim_end_matches('/');
    (!id.is_empty() && !id.contains('/')).then_some((origin, id))
}

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let Some((origin, id)) = video(embed) else {
        return Err(Error("незрозуміла адреса відео".to_string()));
    };
    let body = agent
        .get(format!("{origin}/api/v1/videos/{id}"))
        .call()?
        .body_mut()
        .read_to_string()?;
    let api: Value = serde_json::from_str(&body)
        .map_err(|e| Error(format!("незрозуміла відповідь інстансу: {e}")))?;
    let master = api["streamingPlaylists"]
        .as_array()
        .into_iter()
        .flatten()
        .find_map(|p| p["playlistUrl"].as_str())
        .map(str::to_string);
    let mut stream = match master {
        // Майстер не віддаємо mpv напряму: ffmpeg відкриє всі варіанти одразу.
        Some(master) => {
            let text = agent
                .get(&master)
                .call()
                .map_err(|err| Error(format!("інстанс не віддав плейлист: {err}")))?
                .body_mut()
                .read_to_string()?;
            variant(&text, &master).ok_or_else(|| Error("у відео немає варіантів".to_string()))?
        }
        None => {
            let url = best_file(&api).ok_or_else(|| Error("інстанс не віддав файлів відео".to_string()))?;
            Stream::new(url)
        }
    };
    stream.headers.clear();
    Ok(stream)
}

/// Найбільший за роздільністю варіант майстра; якщо він посилається на окрему
/// аудіогрупу, її доріжка додається як друга для mpv.
fn variant(master: &str, master_url: &str) -> Option<Stream> {
    let audio: Vec<(String, String)> = master
        .lines()
        .filter_map(|line| {
            let group = attribute(line, "GROUP-ID")?;
            let uri = attribute(line, "URI")?;
            line.starts_with("#EXT-X-MEDIA:TYPE=AUDIO")
                .then(|| (group, absolute(master_url, &uri)))
        })
        .collect();
    let mut best: Option<(u64, String, Option<String>)> = None;
    let mut pending: Option<(u64, Option<String>)> = None;
    for line in master.lines() {
        if line.starts_with("#EXT-X-STREAM-INF") {
            let pixels = attribute(line, "RESOLUTION")
                .and_then(|res| {
                    let (w, h) = res.split_once('x')?;
                    w.parse::<u64>().ok().zip(h.parse::<u64>().ok())
                })
                .map(|(w, h)| w * h)
                .unwrap_or(0);
            pending = Some((pixels, attribute(line, "AUDIO")));
        } else if !line.starts_with('#')
            && !line.trim().is_empty()
            && let Some((pixels, group)) = pending.take()
        {
            let better = best
                .as_ref()
                .is_none_or(|(best_pixels, _, _)| pixels >= *best_pixels);
            if better {
                let audio = group.and_then(|g| {
                    audio
                        .iter()
                        .find(|(id, _)| *id == g)
                        .map(|(_, url)| url.clone())
                });
                best = Some((pixels, absolute(master_url, line.trim()), audio));
            }
        }
    }
    let (_, url, audio) = best?;
    let mut stream = Stream::new(url);
    stream.audio = audio.into_iter().collect();
    Some(stream)
}

fn best_file(api: &Value) -> Option<String> {
    api["files"]
        .as_array()?
        .iter()
        .filter(|f| f["fileUrl"].is_string())
        .max_by_key(|f| f["resolution"]["id"].as_u64().unwrap_or(0))?["fileUrl"]
        .as_str()
        .map(str::to_string)
}

/// Значення атрибута `KEY=…` або `KEY="…"` з рядка плейлиста.
fn attribute(line: &str, key: &str) -> Option<String> {
    let start = line.find(&format!("{key}="))? + key.len() + 1;
    let rest = &line[start..];
    let quoted = rest.starts_with('"');
    let body = if quoted { &rest[1..] } else { rest };
    let end = if quoted {
        body.find('"')?
    } else {
        body.find(',').unwrap_or(body.len())
    };
    Some(body[..end].to_string())
}

/// Абсолютна адреса відносно адреси майстра.
fn absolute(base: &str, uri: &str) -> String {
    if uri.starts_with("https://") || uri.starts_with("http://") {
        return uri.to_string();
    }
    if uri.starts_with('/')
        && let Some((scheme, rest)) = base.split_once("://")
        && let Some(path_start) = rest.find('/')
    {
        return format!("{scheme}://{}{uri}", &rest[..path_start]);
    }
    let dir = &base[..base.rfind('/').map_or(0, |i| i + 1)];
    format!("{dir}{uri}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embed_urls_give_instance_and_id() {
        assert_eq!(
            video("https://peertube.in.ua/videos/embed/eaRtWbc1AjSYv6u77fQN88"),
            Some(("https://peertube.in.ua", "eaRtWbc1AjSYv6u77fQN88"))
        );
        assert_eq!(
            video("https://videos.shmalls.pw/videos/watch/qQ1D7XRUZFB8pHP4siuK4w?start=10"),
            Some(("https://videos.shmalls.pw", "qQ1D7XRUZFB8pHP4siuK4w"))
        );
        assert_eq!(video("https://peertube.in.ua/videos/embed/"), None);
        assert_eq!(video("https://ashdi.vip/vod/294356"), None);
    }

    #[test]
    fn muxed_master_gives_best_variant() {
        let master = include_str!("../../tests/fixtures/peertube_master.m3u8");
        let stream = variant(
            master,
            "https://videos.shmalls.pw/static/streaming-playlists/hls/x/master.m3u8",
        )
        .unwrap();
        assert_eq!(
            stream.url,
            "https://videos.shmalls.pw/static/streaming-playlists/hls/x/834a0d33-1210-4def-ab9f-47003d6e121d-1080.m3u8"
        );
        assert!(stream.audio.is_empty());
    }

    #[test]
    fn split_audio_master_gives_variant_and_audio_track() {
        let master = include_str!("../../tests/fixtures/peertube_master_audio.m3u8");
        let stream = variant(
            master,
            "https://media.peertube.in.ua/streaming-playlists/hls/x/master.m3u8",
        )
        .unwrap();
        assert!(stream.url.ends_with("db324504-0156-4d56-abc1-c84ec6fa7170-1040.m3u8"));
        assert_eq!(
            stream.audio,
            ["https://media.peertube.in.ua/streaming-playlists/hls/x/486a01eb-2eec-4fbc-91c0-3c3fcfc40c41-0.m3u8"]
        );
    }

    #[test]
    fn attributes_are_read_from_playlist_lines() {
        let line = r#"#EXT-X-STREAM-INF:BANDWIDTH=1,RESOLUTION=1920x1080,CODECS="avc1",AUDIO="audio""#;
        assert_eq!(attribute(line, "RESOLUTION").as_deref(), Some("1920x1080"));
        assert_eq!(attribute(line, "AUDIO").as_deref(), Some("audio"));
        assert_eq!(attribute(line, "BANDWIDTH").as_deref(), Some("1"));
        assert_eq!(attribute(line, "URI"), None);
    }

    #[test]
    fn without_hls_the_largest_file_is_used() {
        let api = r#"{"streamingPlaylists": [], "files": [
            {"resolution": {"id": 480}, "fileUrl": "https://pt.example/480.mp4"},
            {"resolution": {"id": 1080}, "fileUrl": "https://pt.example/1080.mp4"},
            {"resolution": {"id": 720}, "fileUrl": "https://pt.example/720.mp4"}
        ]}"#;
        assert_eq!(
            best_file(&serde_json::from_str::<Value>(api).unwrap()).as_deref(),
            Some("https://pt.example/1080.mp4")
        );
    }
}
