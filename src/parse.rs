//! Розбір сторінок anitube.in.ua (DLE CMS) і вбудованого плеєра ASHDI.

use std::collections::HashMap;

use scraper::{ElementRef, Html, Node, Selector};

pub const BASE: &str = "https://anitube.in.ua";

/// Посилання з назвою: жанр або рік.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Link {
    pub name: String,
    pub url: String,
}

/// Аніме у списку: каталог, жанр, рік або пошук.
#[derive(Debug, Clone, Default)]
pub struct Card {
    pub title: String,
    pub url: String,
    pub age: Option<String>,
    pub rating: Option<String>,
    /// «Додано 5 СУБ / 4 ОЗВ (…)»: що з'явилося останнім.
    pub added: Option<String>,
    pub fields: Vec<(String, String)>,
    pub description: String,
}

impl Card {
    pub fn field(&self, prefix: &str) -> Option<&str> {
        field(&self.fields, prefix)
    }
}

/// Значення поля за початком назви («Рік» знаходить «Рік виходу аніме»).
pub fn field<'a>(fields: &'a [(String, String)], prefix: &str) -> Option<&'a str> {
    fields
        .iter()
        .find(|(name, _)| name.starts_with(prefix))
        .map(|(_, value)| value.as_str())
}

/// Наступна сторінка списку.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NextPage {
    Url(String),
    /// Номер сторінки результатів пошуку (`search_start`).
    Search(u32),
}

#[derive(Debug, Default)]
pub struct ListingPage {
    pub cards: Vec<Card>,
    pub next: Option<NextPage>,
    pub last_page: Option<u32>,
    /// Скільки всього знайдено (лише для пошуку).
    pub found: Option<u32>,
    /// Повідомлення сайту, напр. «пошук не дав жодних результатів».
    pub notice: Option<String>,
    pub genres: Vec<Link>,
    pub years: Vec<Link>,
}

/// Повна сторінка аніме.
#[derive(Debug, Default)]
pub struct Details {
    pub title: String,
    pub fields: Vec<(String, String)>,
    pub description: String,
    /// `data-news_id` блоку плеєра; немає, якщо на сторінці немає серій.
    pub news_id: Option<String>,
    /// `dle_login_hash`, без нього сайт не віддає список серій.
    pub user_hash: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Episode {
    pub title: String,
    /// Сторінка вбудованого плеєра (ashdi.vip, fenixplay.xyz, …).
    pub url: String,
}

/// Серії одного варіанта: категорія → студія → плеєр.
#[derive(Debug, Clone)]
pub struct Group {
    pub path: Vec<String>,
    pub episodes: Vec<Episode>,
}

impl Group {
    pub fn label(&self) -> String {
        if self.path.is_empty() {
            return "Серії".to_string();
        }
        let parts: Vec<&str> = self.path.iter().map(|p| strip_player(p)).collect();
        parts.join(" · ")
    }

    pub fn player(&self) -> &str {
        self.path.last().map_or("", |p| strip_player(p))
    }

    /// Чи можна дістати прямий потік для mpv.
    pub fn playable(&self) -> bool {
        self.episodes.first().is_some_and(|e| is_direct(&e.url))
    }
}

fn strip_player(label: &str) -> &str {
    label.strip_prefix("ПЛЕЄР ").unwrap_or(label)
}

/// Плеєр, сторінка якого містить пряме HLS-посилання (зараз лише ASHDI).
pub fn is_direct(url: &str) -> bool {
    host(url).is_some_and(|h| h == "ashdi.vip" || h.ends_with(".ashdi.vip"))
}

fn host(url: &str) -> Option<&str> {
    let rest = url.split_once("://")?.1;
    rest.split(['/', '?', '#']).next()
}

pub fn absolute(href: &str) -> String {
    let href = href.trim();
    if href.starts_with("https://") || href.starts_with("http://") {
        href.to_string()
    } else if let Some(rest) = href.strip_prefix("//") {
        format!("https://{rest}")
    } else if href.starts_with('/') {
        format!("{BASE}{href}")
    } else {
        format!("{BASE}/{href}")
    }
}

/// Список аніме: `/anime/`, `/anime/<жанр>/`, `/xfsearch/year/<рік>/` або результати пошуку.
pub fn parse_listing(html: &str) -> ListingPage {
    let doc = Html::parse_document(html);
    ListingPage {
        cards: doc.select(&sel("article.story")).filter_map(parse_card).collect(),
        next: next_page(&doc),
        last_page: last_page(&doc),
        found: found_count(html),
        notice: notice(&doc),
        genres: genres(&doc),
        years: years(&doc),
    }
}

fn parse_card(story: ElementRef) -> Option<Card> {
    let link = story.select(&sel("h2 a[href]")).next()?;
    let title = text(link);
    if title.is_empty() {
        return None;
    }
    let first_text = |css: &str| {
        story
            .select(&sel(css))
            .next()
            .map(text)
            .filter(|t| !t.is_empty())
    };
    Some(Card {
        url: absolute(link.value().attr("href")?),
        title,
        age: first_text(".story_age"),
        rating: first_text(".lexington-box").filter(|r| r.contains('/')),
        added: first_text(".story_link"),
        fields: story
            .select(&sel(".story_infa"))
            .next()
            .map(info_fields)
            .unwrap_or_default(),
        description: first_text(".story_c_text").unwrap_or_default(),
    })
}

fn next_page(doc: &Html) -> Option<NextPage> {
    let link = doc
        .select(&sel(".navigation a"))
        .find(|a| text(*a) == "Наступна")?;
    if let Some(href) = link.value().attr("href").filter(|h| !h.is_empty() && *h != "#") {
        return Some(NextPage::Url(absolute(href)));
    }
    // Пошук гортається через JS: onclick="list_submit(2)".
    let onclick = link.value().attr("onclick")?;
    let start = onclick.find("list_submit(")? + "list_submit(".len();
    let digits: String = onclick[start..]
        .chars()
        .take_while(char::is_ascii_digit)
        .collect();
    digits.parse().ok().map(NextPage::Search)
}

fn last_page(doc: &Html) -> Option<u32> {
    doc.select(&sel(".navigation .navi_pages > *"))
        .filter_map(|e| text(e).parse().ok())
        .max()
}

fn found_count(html: &str) -> Option<u32> {
    const MARK: &str = "За Вашим запитом знайдено";
    let rest = html[html.find(MARK)? + MARK.len()..].trim_start();
    let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
    digits.parse().ok()
}

fn notice(doc: &Html) -> Option<String> {
    let full = text(doc.select(&sel(".info_c")).next()?);
    let message = full.strip_prefix("Інформація").unwrap_or(&full).trim();
    (!message.is_empty()).then(|| message.to_string())
}

/// Жанри з меню «Аніме за жанром» у шапці сайту.
fn genres(doc: &Html) -> Vec<Link> {
    let mut out: Vec<Link> = Vec::new();
    for a in doc.select(&sel(".case a[href]")) {
        let href = a.value().attr("href").unwrap_or_default();
        let path = href.strip_prefix(BASE).unwrap_or(href);
        let Some(slug) = path
            .strip_prefix("/anime/")
            .and_then(|s| s.strip_suffix('/'))
        else {
            continue;
        };
        if slug.is_empty() || slug.contains('/') {
            continue;
        }
        let url = absolute(path);
        let name = text(a);
        if !name.is_empty() && out.iter().all(|l| l.url != url) {
            out.push(Link { name, url });
        }
    }
    out
}

/// Роки з меню «Аніме за роками» та зі сторінки (меню сайту відстає на рік-два).
fn years(doc: &Html) -> Vec<Link> {
    const MARK: &str = "/xfsearch/year/";
    let mut years: Vec<u32> = doc
        .select(&sel("a[href*='/xfsearch/year/']"))
        .filter_map(|a| {
            let href = a.value().attr("href")?;
            let rest = &href[href.find(MARK)? + MARK.len()..];
            rest.split('/').next()?.parse().ok()
        })
        .collect();
    years.sort_unstable_by(|a, b| b.cmp(a));
    years.dedup();
    years
        .into_iter()
        .map(|y| Link {
            name: y.to_string(),
            url: format!("{BASE}{MARK}{y}/"),
        })
        .collect()
}

/// Сторінка аніме: опис, поля та ключі для запиту списку серій.
pub fn parse_details(html: &str) -> Details {
    let doc = Html::parse_document(html);
    let story = doc.select(&sel("article.story")).next();
    let title = story
        .and_then(|s| s.select(&sel("h2")).next())
        .map(own_text)
        .filter(|t| !t.is_empty())
        .or_else(|| {
            doc.select(&sel("meta[property='og:title']"))
                .next()
                .and_then(|m| m.value().attr("content"))
                .map(squash)
        })
        .unwrap_or_default();
    let fields = story
        .and_then(|s| {
            s.select(&sel(".story_c_r"))
                .find(|e| e.select(&sel("strong")).next().is_some())
        })
        .map(info_fields)
        .unwrap_or_default();
    let description = story
        .and_then(|s| {
            s.select(&sel(".story_c_text .my-text"))
                .next()
                .or_else(|| s.select(&sel(".story_c_text")).next())
        })
        .map(text)
        .unwrap_or_default();
    let news_id = doc
        .select(&sel("#playlists-ajax"))
        .next()
        .and_then(|e| e.value().attr("data-news_id"))
        .map(str::to_string);
    Details {
        title,
        fields,
        description,
        news_id,
        user_hash: js_string(html, "dle_login_hash"),
    }
}

/// Відповідь `/engine/ajax/playlists.php`: `{"success": true, "response": "<html>"}`.
pub fn parse_playlist_response(body: &str) -> Result<Vec<Group>, String> {
    let json: serde_json::Value =
        serde_json::from_str(body).map_err(|e| format!("незрозуміла відповідь сайту: {e}"))?;
    if json["success"].as_bool() != Some(true) {
        let message = json["message"].as_str().unwrap_or("сайт не віддав список серій");
        return Err(message.to_string());
    }
    Ok(parse_playlist_html(json["response"].as_str().unwrap_or_default()))
}

/// Дерево плеєра: `li[data-id="0_1_0"]` — назви рівнів, `li[data-file][data-id]` — серії.
pub fn parse_playlist_html(html: &str) -> Vec<Group> {
    let doc = Html::parse_fragment(html);
    let labels: HashMap<&str, String> = doc
        .select(&sel(".playlists-lists li[data-id]"))
        .filter_map(|li| Some((li.value().attr("data-id")?, text(li))))
        .collect();
    let mut groups: Vec<(&str, Group)> = Vec::new();
    for li in doc.select(&sel(".playlists-videos li[data-file]")) {
        let (Some(file), Some(id)) = (li.value().attr("data-file"), li.value().attr("data-id"))
        else {
            continue;
        };
        if file.trim().is_empty() {
            continue;
        }
        let episode = Episode {
            title: text(li),
            url: absolute(file),
        };
        if let Some((_, group)) = groups.iter_mut().find(|(gid, _)| *gid == id) {
            group.episodes.push(episode);
            continue;
        }
        let parts: Vec<&str> = id.split('_').collect();
        let path = (1..=parts.len())
            .filter_map(|n| labels.get(parts[..n].join("_").as_str()).cloned())
            .collect();
        groups.push((
            id,
            Group {
                path,
                episodes: vec![episode],
            },
        ));
    }
    groups.into_iter().map(|(_, group)| group).collect()
}

/// Пряме HLS-посилання зі сторінки ASHDI: `new Playerjs({file: '…/index.m3u8'})`.
pub fn parse_ashdi(html: &str) -> Option<String> {
    let config = html.find("new Playerjs(").map_or(html, |i| &html[i..]);
    let file = js_string(config, "file")?;
    let file = file.trim();
    (file.starts_with("https://") || file.starts_with("http://")).then(|| file.to_string())
}

/// Пари «Назва: значення» з блоків `<dt>`/`<strong>` … `<hr>`.
fn info_fields(container: ElementRef) -> Vec<(String, String)> {
    fn flush(current: &mut Option<(String, String)>, fields: &mut Vec<(String, String)>) {
        if let Some((name, value)) = current.take() {
            let value = squash(&value);
            if !name.is_empty() && !value.is_empty() {
                fields.push((name, value));
            }
        }
    }

    let mut fields = Vec::new();
    let mut current: Option<(String, String)> = None;
    for node in container.children() {
        match node.value() {
            Node::Text(t) => {
                if let Some((_, value)) = current.as_mut() {
                    value.push_str(t);
                }
            }
            Node::Element(e) => {
                let Some(child) = ElementRef::wrap(node) else {
                    continue;
                };
                match e.name() {
                    "dt" | "strong" => {
                        flush(&mut current, &mut fields);
                        let name = text(child).trim_end_matches(':').trim().to_string();
                        current = Some((name, String::new()));
                    }
                    "hr" | "br" | "div" => flush(&mut current, &mut fields),
                    _ => {
                        if let Some((_, value)) = current.as_mut() {
                            value.extend(child.text());
                        }
                    }
                }
            }
            _ => {}
        }
    }
    flush(&mut current, &mut fields);
    fields
}

/// Значення JS-рядка `key = '…'` або `key: "…"`.
fn js_string(src: &str, key: &str) -> Option<String> {
    let mut from = 0;
    while let Some(pos) = src[from..].find(key) {
        let start = from + pos;
        from = start + key.len();
        let standalone = src[..start]
            .chars()
            .next_back()
            .is_none_or(|c| !(c.is_alphanumeric() || c == '_' || c == '.'));
        if !standalone {
            continue;
        }
        let Some(rest) = src[from..].trim_start().strip_prefix(['=', ':']) else {
            continue;
        };
        let rest = rest.trim_start();
        let Some(quote) = rest.chars().next().filter(|c| *c == '\'' || *c == '"') else {
            continue;
        };
        let body = &rest[1..];
        return body.find(quote).map(|end| body[..end].to_string());
    }
    None
}

fn sel(css: &str) -> Selector {
    Selector::parse(css).expect("valid CSS selector")
}

fn text(el: ElementRef) -> String {
    squash(&el.text().collect::<String>())
}

/// Лише власний текст елемента, без дочірніх тегів.
fn own_text(el: ElementRef) -> String {
    let own: String = el
        .children()
        .filter_map(|n| n.value().as_text().map(|t| &**t))
        .collect();
    squash(&own)
}

fn squash(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    const CATALOG: &str = include_str!("../tests/fixtures/catalog.html");
    const SEARCH: &str = include_str!("../tests/fixtures/search.html");
    const SEARCH_EMPTY: &str = include_str!("../tests/fixtures/search_empty.html");
    const ANIME: &str = include_str!("../tests/fixtures/anime.html");
    const PLAYLIST: &str = include_str!("../tests/fixtures/playlist.json");
    const ASHDI: &str = include_str!("../tests/fixtures/ashdi.html");

    #[test]
    fn catalog_cards_and_pagination() {
        let page = parse_listing(CATALOG);
        assert_eq!(page.cards.len(), 11);
        let card = &page.cards[0];
        assert_eq!(card.title, "Багряна маска");
        assert_eq!(card.url, "https://anitube.in.ua/6153-bagryana-maska.html");
        assert_eq!(card.field("Рік"), Some("2026"));
        assert_eq!(card.field("Серій"), Some("5 з ХХ (23 хв.)"));
        assert_eq!(card.field("Категорія"), Some("Бойовик, Сейнен, Фентезі"));
        assert_eq!(card.field("Переклад"), Some("MrCrashFox, Iceblood"));
        assert_eq!(card.rating.as_deref(), Some("9.5/10 (13)"));
        assert_eq!(card.age.as_deref(), Some("16+"));
        assert!(card.added.as_deref().is_some_and(|a| a.starts_with("Додано 5 СУБ")));
        assert!(card.description.starts_with("Маска приносить лихо."));
        assert_eq!(
            page.next,
            Some(NextPage::Url("https://anitube.in.ua/anime/page/3/".into()))
        );
        assert_eq!(page.last_page, Some(348));
        assert_eq!(page.found, None);
    }

    #[test]
    fn header_menus() {
        let page = parse_listing(CATALOG);
        assert_eq!(page.genres.len(), 41);
        assert_eq!(
            page.genres[0],
            Link {
                name: "Антиутопія".into(),
                url: "https://anitube.in.ua/anime/dystopia/".into()
            }
        );
        let years: Vec<&str> = page.years.iter().map(|y| y.name.as_str()).collect();
        assert_eq!(years.first(), Some(&"2026"));
        assert_eq!(years.last(), Some(&"1979"));
        assert_eq!(page.years[0].url, "https://anitube.in.ua/xfsearch/year/2026/");
    }

    #[test]
    fn search_results_page_through_list_submit() {
        let page = parse_listing(SEARCH);
        assert_eq!(page.cards.len(), 10);
        assert_eq!(page.cards[0].title, "Наруто: Ураганні хроніки");
        assert_eq!(page.found, Some(21));
        assert_eq!(page.next, Some(NextPage::Search(2)));
        assert_eq!(page.last_page, Some(3));
    }

    #[test]
    fn empty_search_has_site_notice() {
        let page = parse_listing(SEARCH_EMPTY);
        assert!(page.cards.is_empty());
        assert_eq!(page.next, None);
        assert!(
            page.notice
                .as_deref()
                .is_some_and(|n| n.starts_with("На жаль, пошук на сайті не дав жодних результатів"))
        );
    }

    #[test]
    fn anime_page_details_and_keys() {
        let d = parse_details(ANIME);
        assert_eq!(d.title, "Багряна маска");
        assert_eq!(d.news_id.as_deref(), Some("6153"));
        assert_eq!(
            d.user_hash.as_deref(),
            Some("9a0777513db08628daaa8ad9557c5acf7016f3ee")
        );
        assert_eq!(field(&d.fields, "Жанр"), Some("Бойовик, Сейнен, Фентезі"));
        assert_eq!(field(&d.fields, "Режисер"), Some("Tetsuaki Watanabe"));
        assert_eq!(field(&d.fields, "Серій"), Some("5 з ХХ (23 хв.)"));
        assert!(d.description.starts_with("Маска приносить лихо."));
    }

    #[test]
    fn playlist_groups_follow_tree_labels() {
        let groups = parse_playlist_response(PLAYLIST).unwrap();
        assert_eq!(groups.len(), 11);
        let first = &groups[0];
        assert_eq!(first.path, ["СУБТИТРИ", "MrCrashFox", "ПЛЕЄР ASHDI"]);
        assert_eq!(first.label(), "СУБТИТРИ · MrCrashFox · ASHDI");
        assert_eq!(first.episodes.len(), 5);
        assert_eq!(
            first.episodes[0],
            Episode {
                title: "1 серія".into(),
                url: "https://ashdi.vip/vod/294356".into()
            }
        );
        assert!(first.playable());
        let moon = &groups[1];
        assert_eq!(moon.player(), "MOON");
        assert!(!moon.playable());
        assert_eq!(
            groups.iter().filter(|g| g.path[0] == "ОЗВУЧЕННЯ").count(),
            6
        );
    }

    #[test]
    fn playlist_error_message_is_reported() {
        let err = parse_playlist_response(r#"{"success":false,"message":"Помилка 200"}"#);
        assert_eq!(err.unwrap_err(), "Помилка 200");
    }

    #[test]
    fn ashdi_embed_gives_hls_url() {
        assert_eq!(
            parse_ashdi(ASHDI).as_deref(),
            Some(
                "https://ashdi.vip/video09/1/new/bagryana_maska/s01/s01ep01_294356/hls/DK6Xi3WMjuRZmhH+Bow=/index.m3u8"
            )
        );
    }
}
