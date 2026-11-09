//! HTTP-запити до anitube.in.ua; плеєри серій — у модулі `hosts`.

use std::{fmt, time::Duration};

use ureq::Agent;

use crate::{
    hosts::{self, Host, Stream},
    parse::{self, Episode, BASE, Details, Group, Link, ListingPage, NextPage},
};

/// Firefox: деякі хостинги віддають відео лише браузерам.
pub const USER_AGENT: &str = "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0";

/// Помилка з поясненням для рядка стану.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Error(pub String);

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl From<ureq::Error> for Error {
    fn from(err: ureq::Error) -> Self {
        Error(match err {
            ureq::Error::StatusCode(429) => {
                "сайт тимчасово обмежив запити (HTTP 429), зачекайте хвилину".to_string()
            }
            ureq::Error::StatusCode(code @ 400..=499) => format!("сайт відхилив запит (HTTP {code})"),
            ureq::Error::StatusCode(code) => format!("сайт недоступний (HTTP {code})"),
            ureq::Error::Timeout(_) => "сайт не відповідає (тайм-аут)".to_string(),
            ureq::Error::HostNotFound | ureq::Error::ConnectionFailed => {
                "немає з'єднання з сайтом".to_string()
            }
            other => format!("помилка мережі: {other}"),
        })
    }
}

pub type Result<T, E = Error> = std::result::Result<T, E>;

/// Що показує список.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Source {
    Latest,
    Genre(Link),
    Year(Link),
    Search(String),
}

/// Конкретна сторінка списку.
#[derive(Debug, Clone)]
pub enum PageRef {
    Url(String),
    Search { query: String, start: u32 },
}

impl Source {
    pub fn title(&self) -> String {
        match self {
            Source::Latest => "Новинки".to_string(),
            Source::Genre(genre) => format!("Жанр: {}", genre.name),
            Source::Year(year) => format!("Рік: {}", year.name),
            Source::Search(query) => format!("Пошук: {query}"),
        }
    }

    pub fn first_page(&self) -> PageRef {
        match self {
            Source::Latest => PageRef::Url(format!("{BASE}/anime/")),
            Source::Genre(link) | Source::Year(link) => PageRef::Url(link.url.clone()),
            Source::Search(query) => PageRef::Search {
                query: query.clone(),
                start: 1,
            },
        }
    }

    pub fn page(&self, next: &NextPage) -> Option<PageRef> {
        match (self, next) {
            (_, NextPage::Url(url)) => Some(PageRef::Url(url.clone())),
            (Source::Search(query), NextPage::Search(start)) => Some(PageRef::Search {
                query: query.clone(),
                start: *start,
            }),
            _ => None,
        }
    }
}

#[derive(Clone)]
pub struct Site {
    agent: Agent,
}

impl Site {
    pub fn new() -> Self {
        let agent = Agent::config_builder()
            .user_agent(USER_AGENT)
            .timeout_global(Some(Duration::from_secs(60)))
            .build()
            .new_agent();
        Site { agent }
    }

    pub fn listing(&self, page: &PageRef) -> Result<ListingPage> {
        let request = match page {
            PageRef::Url(url) => self.agent.get(url),
            PageRef::Search { query, start } => self
                .agent
                .get(format!("{BASE}/index.php"))
                .query("do", "search")
                .query("subaction", "search")
                .query("story", query)
                .query("search_start", start.to_string()),
        };
        let html = request.call()?.body_mut().read_to_string()?;
        Ok(parse::parse_listing(&html))
    }

    /// Сторінка аніме та дерево серій (озвучка/субтитри → студія → плеєр).
    pub fn anime(&self, url: &str) -> Result<(Details, Vec<Group>)> {
        let html = self.agent.get(url).call()?.body_mut().read_to_string()?;
        let details = parse::parse_details(&html);
        let Some(news_id) = details.news_id.clone() else {
            return Ok((details, Vec::new()));
        };
        let Some(user_hash) = details.user_hash.clone() else {
            return Err(Error("на сторінці немає ключа dle_login_hash".to_string()));
        };
        // Без X-Requested-With і Referer сайт відповідає 403.
        let body = self
            .agent
            .post(format!("{BASE}/engine/ajax/playlists.php"))
            .header("X-Requested-With", "XMLHttpRequest")
            .header("Referer", url)
            .send_form([
                ("news_id", news_id.as_str()),
                ("xfield", "playlist"),
                ("user_hash", user_hash.as_str()),
            ])?
            .body_mut()
            .read_to_string()?;
        let mut groups = parse::parse_playlist_response(&body).map_err(Error)?;
        // UFDUB ховає цілий сезон в одному вбудовуванні — розкриваємо його на серії.
        for group in &mut groups {
            if let [episode] = &group.episodes[..]
                && Host::of(&episode.url) == Some(Host::Ufdub)
                && let Ok(list) = hosts::ufdub::episodes(&self.agent, &episode.url)
                && !list.is_empty()
            {
                group.episodes = list
                    .into_iter()
                    .map(|(title, url)| Episode { title, url })
                    .collect();
            }
        }
        Ok((details, groups))
    }

    /// Пряме посилання на серію з її вбудованого плеєра.
    pub fn stream(&self, embed_url: &str) -> Result<Stream> {
        hosts::resolve(&self.agent, embed_url)
    }
}
