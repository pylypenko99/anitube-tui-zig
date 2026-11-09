//! UFDUB (video.ufdub.com): одне вбудовування — цілий сезон. Список серій лежить
//! у масиві `var a = […]` на сторінці плеєра; кожна адреса грає в mpv напряму.

use ureq::Agent;

use super::Stream;
use crate::site::{Error, Result};

/// Серії сезону зі сторінки `VP.php`: `[["Назва", "адреса"], …]`.
pub fn episodes(agent: &Agent, embed: &str) -> Result<Vec<(String, String)>> {
    let html = agent
        .get(embed)
        .call()
        .map_err(|err| Error(format!("не вдалося отримати список серій: {err}")))?
        .body_mut()
        .read_to_string()?;
    parse(&html).ok_or_else(|| Error("змінилася сторінка плеєра".to_string()))
}

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    // Адреси VIDEOS.php віддають відео самі (302 на Dropbox) — їх не чіпаємо.
    if embed.contains("VIDEOS.php") {
        return Ok(Stream::new(embed.to_string()));
    }
    episodes(agent, embed)?
        .first()
        .map(|(_, url)| Stream::new(url.clone()))
        .ok_or_else(|| Error("у цьому плеєрі немає серій".to_string()))
}

/// `var a = [['Назва','mp4','адреса'], …]`; тип `mp4` лишається, решта (трейлери тощо) — ні.
fn parse(html: &str) -> Option<Vec<(String, String)>> {
    let body = html
        .split_once("var a")?
        .1
        .trim_start()
        .strip_prefix('=')?
        .trim_start()
        .strip_prefix('[')?;
    let mut items = Vec::new();
    let mut rest = body;
    while rest.trim_start().starts_with('[') {
        let Some(((title, kind, url), tail)) = array_item(rest.trim_start()) else {
            break;
        };
        if kind == "mp4" {
            items.push((title, url));
        }
        rest = tail.trim_start().strip_prefix(',').unwrap_or(tail);
    }
    Some(items)
}

/// `['a','b','c']` (четвертий елемент, аудіодоріжка, ігнорується) → значення і хвіст після `]`.
fn array_item(src: &str) -> Option<((String, String, String), &str)> {
    let mut rest = src.strip_prefix('[')?.trim_start();
    let mut values = Vec::new();
    for _ in 0..4 {
        let quote = rest.chars().next()?;
        if quote != '\'' && quote != '"' {
            return None;
        }
        let value = &rest[1..];
        let end = value.find(quote)?;
        values.push(value[..end].to_string());
        rest = value[end + 1..].trim_start();
        match rest.strip_prefix(',') {
            Some(tail) => rest = tail.trim_start(),
            None => break,
        }
    }
    let tail = rest.strip_prefix(']')?;
    Some((
        (values.first()?.clone(), values.get(1)?.clone(), values.get(2)?.clone()),
        tail,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn series_page_lists_episodes() {
        let list = parse(include_str!("../../tests/fixtures/ufdub.html")).unwrap();
        assert_eq!(list.len(), 14);
        assert_eq!(list[0].0, "Серія 1");
        assert_eq!(
            list[0].1,
            "https://ufdub.com/video/VIDEOS.php?ID=2281&TAB=Основа&Seriya=Серія 1&POS=1"
        );
        assert_eq!(list[13].0, "OVA 2");
    }
}
