//! Стан програми, клавіші та фонові завдання (мережа, плеєр).

use std::{
    collections::HashSet,
    io::{self, BufRead, BufReader},
    process::{Child, ChildStdout},
    sync::mpsc::{self, Receiver, Sender},
    thread,
    time::Duration,
};

use ratatui::{
    DefaultTerminal,
    crossterm::event::{self, Event, KeyCode, KeyEvent, KeyEventKind, KeyModifiers},
    widgets::ListState,
};

use crate::{
    hosts::Stream,
    parse::{Card, Details, Episode, Group, Link, ListingPage, NextPage},
    player::{self, Player},
    site::{self, PageRef, Site, Source},
    ui,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Screen {
    Catalog,
    Anime,
}

pub struct Catalog {
    pub source: Source,
    req: u64,
    pub items: Vec<Card>,
    seen: HashSet<String>,
    pub state: ListState,
    next: Option<NextPage>,
    pub pages: u32,
    pub last_page: Option<u32>,
    pub found: Option<u32>,
    pub loading: bool,
    pub error: Option<String>,
    pub notice: Option<String>,
    /// Скільки рядків списку видно на екрані (оновлює UI).
    pub viewport: usize,
}

impl Catalog {
    fn new(source: Source, req: u64) -> Self {
        Catalog {
            source,
            req,
            items: Vec::new(),
            seen: HashSet::new(),
            state: ListState::default(),
            next: None,
            pages: 0,
            last_page: None,
            found: None,
            loading: true,
            error: None,
            notice: None,
            viewport: 0,
        }
    }

    pub fn selected(&self) -> Option<&Card> {
        self.items.get(self.state.selected()?)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pane {
    Groups,
    Episodes,
}

pub struct AnimeView {
    pub card: Card,
    req: u64,
    pub loading: bool,
    pub error: Option<String>,
    pub details: Option<Details>,
    pub groups: Vec<Group>,
    pub group_state: ListState,
    pub episode_state: ListState,
    pub focus: Pane,
}

impl AnimeView {
    fn new(card: Card, req: u64) -> Self {
        AnimeView {
            card,
            req,
            loading: true,
            error: None,
            details: None,
            groups: Vec::new(),
            group_state: ListState::default(),
            episode_state: ListState::default(),
            focus: Pane::Episodes,
        }
    }

    pub fn title(&self) -> &str {
        self.details
            .as_ref()
            .map(|d| d.title.as_str())
            .filter(|t| !t.is_empty())
            .unwrap_or(&self.card.title)
    }

    pub fn group(&self) -> Option<&Group> {
        self.groups.get(self.group_state.selected()?)
    }

    fn episode(&self) -> Option<&Episode> {
        self.group()?.episodes.get(self.episode_state.selected()?)
    }
}

pub enum Popup {
    Genres(ListState),
    Years(ListState),
    Search(String),
    Help,
}

/// Що відтворюється. Серії скопійовано, щоб автопродовження працювало й після виходу зі сторінки.
#[derive(Debug, Clone)]
pub struct PlayTarget {
    pub anime: String,
    anime_url: String,
    group: usize,
    episodes: Vec<Episode>,
    index: usize,
}

impl PlayTarget {
    pub fn episode(&self) -> &Episode {
        &self.episodes[self.index]
    }

    fn next(&self) -> Option<PlayTarget> {
        (self.index + 1 < self.episodes.len()).then(|| PlayTarget {
            index: self.index + 1,
            ..self.clone()
        })
    }

    fn title(&self) -> String {
        format!("{} — {}", self.anime, self.episode().title)
    }
}

pub struct Playback {
    id: u64,
    child: Child,
    pub target: PlayTarget,
    pub progress: Option<String>,
}

pub struct Status {
    pub text: String,
    pub error: bool,
}

enum Msg {
    Listing {
        req: u64,
        result: site::Result<ListingPage>,
    },
    Anime {
        req: u64,
        result: site::Result<(Details, Vec<Group>)>,
    },
    Stream {
        req: u64,
        target: PlayTarget,
        result: site::Result<Stream>,
    },
    Progress {
        id: u64,
        text: String,
    },
    Exited {
        id: u64,
        reason: Option<String>,
        last_line: Option<String>,
    },
    Failed(String),
}

pub struct App {
    site: Site,
    player: Player,
    tx: Sender<Msg>,
    rx: Receiver<Msg>,
    seq: u64,
    pub screen: Screen,
    pub catalog: Catalog,
    pub anime: Option<AnimeView>,
    pub popup: Option<Popup>,
    pub genres: Vec<Link>,
    pub years: Vec<Link>,
    pub status: Option<Status>,
    /// Серія, для якої зараз шукається пряме посилання: (запит, назва).
    resolving: Option<(u64, String)>,
    pub playback: Option<Playback>,
    /// Серії, запущені за цей сеанс.
    pub watched: HashSet<String>,
    pub autoplay: bool,
    pub tick: usize,
    quit: bool,
}

impl App {
    pub fn new(site: Site, player: Player) -> Self {
        let (tx, rx) = mpsc::channel();
        App {
            site,
            player,
            tx,
            rx,
            seq: 0,
            screen: Screen::Catalog,
            catalog: Catalog::new(Source::Latest, 0),
            anime: None,
            popup: None,
            genres: Vec::new(),
            years: Vec::new(),
            status: None,
            resolving: None,
            playback: None,
            watched: HashSet::new(),
            autoplay: true,
            tick: 0,
            quit: false,
        }
    }

    pub fn run(mut self, terminal: &mut DefaultTerminal) -> io::Result<()> {
        self.load_catalog(Source::Latest);
        while !self.quit {
            terminal.draw(|frame| ui::draw(frame, &mut self))?;
            if event::poll(Duration::from_millis(100))?
                && let Event::Key(key) = event::read()?
                // Windows надсилає і натискання, і відпускання клавіш.
                && key.kind == KeyEventKind::Press
            {
                self.on_key(key);
            }
            while let Ok(msg) = self.rx.try_recv() {
                self.on_msg(msg);
            }
            self.tick = self.tick.wrapping_add(1);
        }
        self.stop_playback();
        Ok(())
    }

    /// Що зараз завантажується (для індикатора в рядку стану).
    pub fn activity(&self) -> Option<String> {
        if let Some((_, title)) = &self.resolving {
            return Some(format!("Отримую відео: {title}"));
        }
        if self.screen == Screen::Anime && self.anime.as_ref().is_some_and(|v| v.loading) {
            return Some("Завантажую сторінку аніме…".to_string());
        }
        if self.catalog.loading {
            return Some(if self.catalog.items.is_empty() {
                "Завантажую список…".to_string()
            } else {
                "Завантажую наступну сторінку…".to_string()
            });
        }
        None
    }

    fn next_req(&mut self) -> u64 {
        self.seq += 1;
        self.seq
    }

    fn info(&mut self, text: impl Into<String>) {
        self.status = Some(Status {
            text: text.into(),
            error: false,
        });
    }

    fn error(&mut self, text: impl Into<String>) {
        self.status = Some(Status {
            text: text.into(),
            error: true,
        });
    }

    fn on_key(&mut self, key: KeyEvent) {
        // AltGr на Windows приходить як Ctrl+Alt — це звичайний символ.
        let ctrl = key.modifiers.contains(KeyModifiers::CONTROL)
            && !key.modifiers.contains(KeyModifiers::ALT);
        if ctrl && key.code == KeyCode::Char('c') {
            self.quit = true;
            return;
        }
        if self.popup.is_some() {
            self.on_popup_key(key, ctrl);
            return;
        }
        match key.code {
            KeyCode::Char('q') => self.quit = true,
            KeyCode::Char('?') | KeyCode::F(1) => self.popup = Some(Popup::Help),
            KeyCode::Char('/' | 's') => self.popup = Some(Popup::Search(String::new())),
            KeyCode::Char('g') => self.open_menu(true),
            KeyCode::Char('y') => self.open_menu(false),
            KeyCode::Char('n') => self.load_catalog(Source::Latest),
            KeyCode::Char('a') => {
                self.autoplay = !self.autoplay;
                self.info(if self.autoplay {
                    "Автопродовження увімкнено: після серії запуститься наступна"
                } else {
                    "Автопродовження вимкнено"
                });
            }
            KeyCode::Char('x') => {
                if self.playback.is_some() || self.resolving.is_some() {
                    self.resolving = None;
                    self.stop_playback();
                    self.info("Відтворення зупинено");
                }
            }
            _ => match self.screen {
                Screen::Catalog => self.on_catalog_key(key),
                Screen::Anime => self.on_anime_key(key),
            },
        }
    }

    fn on_popup_key(&mut self, key: KeyEvent, ctrl: bool) {
        let genres = matches!(self.popup, Some(Popup::Genres(_)));
        let Some(popup) = self.popup.as_mut() else {
            return;
        };
        match popup {
            Popup::Help => self.popup = None,
            Popup::Search(query) => match key.code {
                KeyCode::Esc => self.popup = None,
                KeyCode::Enter => {
                    let query = query.trim().to_string();
                    self.popup = None;
                    if !query.is_empty() {
                        self.load_catalog(Source::Search(query));
                    }
                }
                KeyCode::Backspace => {
                    query.pop();
                }
                KeyCode::Char('u') if ctrl => query.clear(),
                KeyCode::Char(c) if !ctrl => query.push(c),
                _ => {}
            },
            Popup::Genres(state) | Popup::Years(state) => {
                let links = if genres { &self.genres } else { &self.years };
                match key.code {
                    KeyCode::Esc | KeyCode::Char('q') => self.popup = None,
                    KeyCode::Enter => {
                        let link = state.selected().and_then(|i| links.get(i)).cloned();
                        self.popup = None;
                        if let Some(link) = link {
                            self.load_catalog(if genres {
                                Source::Genre(link)
                            } else {
                                Source::Year(link)
                            });
                        }
                    }
                    code => {
                        navigate(state, links.len(), code);
                    }
                }
            }
        }
    }

    fn open_menu(&mut self, genres: bool) {
        let links = if genres { &self.genres } else { &self.years };
        if links.is_empty() {
            self.error("Меню ще не завантажено: зачекайте на список або натисніть r");
            return;
        }
        let current = match (&self.catalog.source, genres) {
            (Source::Genre(link), true) | (Source::Year(link), false) => {
                links.iter().position(|l| l == link)
            }
            _ => None,
        };
        let state = ListState::default().with_selected(Some(current.unwrap_or(0)));
        self.popup = Some(if genres {
            Popup::Genres(state)
        } else {
            Popup::Years(state)
        });
    }

    fn on_catalog_key(&mut self, key: KeyEvent) {
        if navigate(&mut self.catalog.state, self.catalog.items.len(), key.code) {
            self.maybe_load_more();
            return;
        }
        match key.code {
            KeyCode::Enter | KeyCode::Right | KeyCode::Char('l') => {
                if let Some(card) = self.catalog.selected().cloned() {
                    self.open_anime(card, false);
                }
            }
            KeyCode::Char('o') => {
                if let Some(url) = self.catalog.selected().map(|c| c.url.clone()) {
                    self.open_browser(url);
                }
            }
            KeyCode::Char('r') => {
                if self.catalog.error.is_some() && !self.catalog.items.is_empty() {
                    self.load_more();
                } else {
                    self.load_catalog(self.catalog.source.clone());
                }
            }
            KeyCode::Esc if self.catalog.source != Source::Latest => {
                self.load_catalog(Source::Latest);
            }
            _ => {}
        }
    }

    fn on_anime_key(&mut self, key: KeyEvent) {
        let Some(view) = self.anime.as_mut() else {
            self.screen = Screen::Catalog;
            return;
        };
        match key.code {
            KeyCode::Esc | KeyCode::Backspace => self.screen = Screen::Catalog,
            KeyCode::Tab | KeyCode::BackTab => {
                view.focus = match view.focus {
                    Pane::Groups => Pane::Episodes,
                    Pane::Episodes => Pane::Groups,
                };
            }
            KeyCode::Left | KeyCode::Char('h') => view.focus = Pane::Groups,
            KeyCode::Right | KeyCode::Char('l') => view.focus = Pane::Episodes,
            KeyCode::Enter if view.focus == Pane::Groups => {
                if view.group().is_some() {
                    view.focus = Pane::Episodes;
                }
            }
            KeyCode::Enter => self.play_selected(),
            KeyCode::Char('r') => {
                let card = view.card.clone();
                self.open_anime(card, true);
            }
            KeyCode::Char('o') => {
                let episode = match view.focus {
                    Pane::Episodes => view.episode().map(|e| e.url.clone()),
                    Pane::Groups => None,
                };
                let url = episode.unwrap_or_else(|| view.card.url.clone());
                self.open_browser(url);
            }
            code => match view.focus {
                Pane::Groups => {
                    if navigate(&mut view.group_state, view.groups.len(), code) {
                        // Номер серії зберігається при зміні озвучки.
                        let len = view.group().map_or(0, |g| g.episodes.len());
                        let episode = view.episode_state.selected().unwrap_or(0);
                        view.episode_state
                            .select((len > 0).then(|| episode.min(len - 1)));
                    }
                }
                Pane::Episodes => {
                    let len = view.group().map_or(0, |g| g.episodes.len());
                    navigate(&mut view.episode_state, len, code);
                }
            },
        }
    }

    fn load_catalog(&mut self, source: Source) {
        self.screen = Screen::Catalog;
        let req = self.next_req();
        let page = source.first_page();
        self.catalog = Catalog::new(source, req);
        self.fetch_listing(req, page);
    }

    fn load_more(&mut self) {
        let Some(page) = self
            .catalog
            .next
            .as_ref()
            .and_then(|next| self.catalog.source.page(next))
        else {
            return;
        };
        self.catalog.loading = true;
        self.catalog.error = None;
        self.fetch_listing(self.catalog.req, page);
    }

    /// Догружає сторінки, поки до кінця списку менше ніж екран.
    fn maybe_load_more(&mut self) {
        let catalog = &self.catalog;
        let margin = catalog.viewport.max(3);
        let near_end = catalog
            .state
            .selected()
            .is_some_and(|i| i + margin >= catalog.items.len());
        if near_end && !catalog.loading && catalog.error.is_none() && catalog.next.is_some() {
            self.load_more();
        }
    }

    fn fetch_listing(&self, req: u64, page: PageRef) {
        let (site, tx) = (self.site.clone(), self.tx.clone());
        thread::spawn(move || {
            let result = site.listing(&page);
            let _ = tx.send(Msg::Listing { req, result });
        });
    }

    fn open_anime(&mut self, card: Card, reload: bool) {
        self.screen = Screen::Anime;
        let same = self
            .anime
            .as_ref()
            .is_some_and(|v| v.card.url == card.url && v.error.is_none());
        if same && !reload {
            return;
        }
        let req = self.next_req();
        let url = card.url.clone();
        self.anime = Some(AnimeView::new(card, req));
        let (site, tx) = (self.site.clone(), self.tx.clone());
        thread::spawn(move || {
            let result = site.anime(&url);
            let _ = tx.send(Msg::Anime { req, result });
        });
    }

    fn play_selected(&mut self) {
        let Some(view) = &self.anime else {
            return;
        };
        let (Some(group_index), Some(index)) =
            (view.group_state.selected(), view.episode_state.selected())
        else {
            return;
        };
        let Some(group) = view.groups.get(group_index) else {
            return;
        };
        if index >= group.episodes.len() {
            return;
        }
        if !group.playable() {
            let message = match group.dead() {
                Some(reason) => format!("Плеєр {} більше не працює: {reason}", group.player()),
                None => format!(
                    "Плеєр {} не підтримується — o: відкрити серію в браузері",
                    group.player()
                ),
            };
            self.error(message);
            return;
        }
        let target = PlayTarget {
            anime: view.title().to_string(),
            anime_url: view.card.url.clone(),
            group: group_index,
            episodes: group.episodes.clone(),
            index,
        };
        self.resolve(target);
    }

    /// Шукає пряме посилання на серію у фоні; плеєр стартує після відповіді.
    fn resolve(&mut self, target: PlayTarget) {
        let req = self.next_req();
        self.resolving = Some((req, target.title()));
        let url = target.episode().url.clone();
        let (site, tx) = (self.site.clone(), self.tx.clone());
        thread::spawn(move || {
            let result = site.stream(&url);
            let _ = tx.send(Msg::Stream {
                req,
                target,
                result,
            });
        });
    }

    fn launch(&mut self, target: PlayTarget, stream: &Stream) {
        self.stop_playback();
        let title = target.title();
        match self.player.spawn(stream, &title) {
            Ok(mut child) => {
                let id = self.next_req();
                if let Some(stdout) = child.stdout.take() {
                    watch_player(id, stdout, self.tx.clone());
                }
                self.watched.insert(target.episode().url.clone());
                if let Some(view) = self.anime.as_mut()
                    && view.card.url == target.anime_url
                {
                    view.group_state.select(Some(target.group));
                    view.episode_state.select(Some(target.index));
                }
                self.info(format!("Відтворення: {title}"));
                self.playback = Some(Playback {
                    id,
                    child,
                    target,
                    progress: None,
                });
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => self.error(format!(
                "Плеєр «{}» не знайдено. Встановіть mpv (https://mpv.io/installation/) або вкажіть --player",
                self.player.name()
            )),
            Err(err) => self.error(format!(
                "Не вдалося запустити «{}»: {err}",
                self.player.name()
            )),
        }
    }

    fn stop_playback(&mut self) {
        if let Some(mut playback) = self.playback.take() {
            let _ = playback.child.kill();
            let _ = playback.child.wait();
        }
    }

    fn open_browser(&mut self, url: String) {
        self.info(format!("Відкриваю в браузері: {url}"));
        let tx = self.tx.clone();
        thread::spawn(move || {
            if let Err(err) = open::that_detached(&url) {
                let _ = tx.send(Msg::Failed(format!("Не вдалося відкрити браузер: {err}")));
            }
        });
    }

    fn on_msg(&mut self, msg: Msg) {
        match msg {
            Msg::Listing { req, result } => self.on_listing(req, result),
            Msg::Anime { req, result } => self.on_anime(req, result),
            Msg::Stream {
                req,
                target,
                result,
            } => {
                if self.resolving.as_ref().map(|(r, _)| *r) != Some(req) {
                    return;
                }
                self.resolving = None;
                match result {
                    Ok(stream) => self.launch(target, &stream),
                    Err(err) => self.error(format!("{}: {err}", target.title())),
                }
            }
            Msg::Progress { id, text } => {
                if let Some(playback) = self.playback.as_mut()
                    && playback.id == id
                {
                    playback.progress = Some(text);
                }
            }
            Msg::Exited {
                id,
                reason,
                last_line,
            } => self.on_exited(id, reason, last_line),
            Msg::Failed(text) => self.error(text),
        }
    }

    fn on_listing(&mut self, req: u64, result: site::Result<ListingPage>) {
        if req != self.catalog.req {
            return;
        }
        let catalog = &mut self.catalog;
        catalog.loading = false;
        let page = match result {
            Ok(page) => page,
            Err(err) => {
                catalog.error = Some(err.0);
                return;
            }
        };
        if self.genres.is_empty() {
            self.genres = page.genres;
        }
        if self.years.is_empty() {
            self.years = page.years;
        }
        for card in page.cards {
            if catalog.seen.insert(card.url.clone()) {
                catalog.items.push(card);
            }
        }
        catalog.next = page.next;
        catalog.pages += 1;
        catalog.last_page = page.last_page.or(catalog.last_page);
        catalog.found = page.found.or(catalog.found);
        if catalog.items.is_empty() {
            catalog.notice = Some(page.notice.unwrap_or_else(|| "Тут поки порожньо".to_string()));
        } else if catalog.state.selected().is_none() {
            catalog.state.select(Some(0));
        }
        self.maybe_load_more();
    }

    fn on_anime(&mut self, req: u64, result: site::Result<(Details, Vec<Group>)>) {
        let Some(view) = self.anime.as_mut().filter(|v| v.req == req) else {
            return;
        };
        view.loading = false;
        let (details, groups) = match result {
            Ok(loaded) => loaded,
            Err(err) => {
                view.error = Some(err.0);
                return;
            }
        };
        view.details = Some(details);
        view.groups = groups;
        let playing = self
            .playback
            .as_ref()
            .map(|p| &p.target)
            .filter(|t| t.anime_url == view.card.url && t.group < view.groups.len());
        let (group, episode) = match playing {
            Some(target) => (Some(target.group), Some(target.index)),
            None => {
                let group = default_group(&view.groups);
                (group, group.map(|_| 0))
            }
        };
        view.group_state.select(group);
        view.episode_state.select(episode);
        view.focus = if group.is_some() {
            Pane::Episodes
        } else {
            Pane::Groups
        };
    }

    fn on_exited(&mut self, id: u64, reason: Option<String>, last_line: Option<String>) {
        let Some(mut playback) = self.playback.take_if(|p| p.id == id) else {
            return;
        };
        let _ = playback.child.wait();
        match reason.as_deref() {
            Some("End of file") => match playback.target.next() {
                Some(next) if self.autoplay => {
                    self.info(format!("Далі: {}", next.episode().title));
                    self.resolve(next);
                }
                _ => self.info("Перегляд завершено"),
            },
            Some("Quit") | None => self.info("Плеєр закрито"),
            Some(other) => {
                let detail = last_line.map(|l| format!(": {l}")).unwrap_or_default();
                self.error(format!("Плеєр завершився з помилкою ({other}){detail}"));
            }
        }
    }
}

/// Типовий варіант: українська озвучка в плеєрі з прямим потоком.
fn default_group(groups: &[Group]) -> Option<usize> {
    groups
        .iter()
        .position(|g| g.playable() && g.path.first().is_some_and(|p| p.starts_with("ОЗВУЧ")))
        .or_else(|| groups.iter().position(Group::playable))
        .or_else(|| (!groups.is_empty()).then_some(0))
}

/// Переміщення у списку; повертає `true`, якщо клавіша навігаційна.
fn navigate(state: &mut ListState, len: usize, code: KeyCode) -> bool {
    let delta: isize = match code {
        KeyCode::Up | KeyCode::Char('k') => -1,
        KeyCode::Down | KeyCode::Char('j') => 1,
        KeyCode::PageUp => -10,
        KeyCode::PageDown => 10,
        KeyCode::Home => isize::MIN,
        KeyCode::End => isize::MAX,
        _ => return false,
    };
    if len > 0 {
        let current = state.selected().unwrap_or(0) as isize;
        let target = current.saturating_add(delta).clamp(0, len as isize - 1);
        state.select(Some(target as usize));
    }
    true
}

/// Читає вивід mpv: прогрес і причину завершення (`Exiting... (End of file)`).
fn watch_player(id: u64, stdout: ChildStdout, tx: Sender<Msg>) {
    thread::spawn(move || {
        let mut reader = BufReader::new(stdout);
        let mut buf = Vec::new();
        let (mut reason, mut last_line, mut shown) = (None, None, String::new());
        loop {
            buf.clear();
            match reader.read_until(b'\n', &mut buf) {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
            let chunk = String::from_utf8_lossy(&buf);
            for line in chunk.split('\r').map(str::trim).filter(|l| !l.is_empty()) {
                if let Some(exit) = player::exit_reason(line) {
                    reason = Some(exit.to_string());
                } else if let Some(progress) = player::progress(line) {
                    if progress != shown {
                        shown.clone_from(&progress);
                        if tx.send(Msg::Progress { id, text: progress }).is_err() {
                            return;
                        }
                    }
                } else {
                    last_line = Some(line.to_string());
                }
            }
        }
        let _ = tx.send(Msg::Exited {
            id,
            reason,
            last_line,
        });
    });
}
