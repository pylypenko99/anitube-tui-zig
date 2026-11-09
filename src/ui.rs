//! Відмальовування інтерфейсу.

use ratatui::{
    Frame,
    layout::{Constraint, Layout, Rect},
    style::{Color, Modifier, Style},
    text::{Line, Span, Text},
    widgets::{Block, Clear, List, ListItem, ListState, Paragraph, Wrap},
};

use crate::{
    app::{App, Catalog, Pane, Popup, Screen},
    parse::{Card, Link},
};

const ACCENT: Color = Color::Cyan;
const LABEL: Style = Style::new().fg(Color::Yellow);
const DIM: Style = Style::new().fg(Color::DarkGray);
const SELECTED: Style = Style::new().add_modifier(Modifier::REVERSED);
const SPINNER: [&str; 4] = ["|", "/", "-", "\\"];

const HELP: &[(&str, &str)] = &[
    ("", "Список"),
    ("↑ ↓  j k  PgUp PgDn", "вибір (далі сторінки догружаються самі)"),
    ("Enter  →", "відкрити аніме"),
    ("/  s", "пошук"),
    ("g  y", "жанри, роки"),
    ("n", "новинки"),
    ("o", "відкрити в браузері"),
    ("r", "оновити"),
    ("", "Аніме"),
    ("Tab  ← →", "озвучка ↔ серії"),
    ("Enter", "дивитися серію в mpv"),
    ("o", "серія в браузері (якщо плеєр не підтримується)"),
    ("Esc", "назад до списку"),
    ("", "Відтворення"),
    ("a", "автопродовження: наступна серія після кінця"),
    ("x", "зупинити відтворення"),
    ("q", "вихід (зупиняє mpv)"),
];

pub fn draw(frame: &mut Frame, app: &mut App) {
    let [header, body, status, keys] = Layout::vertical([
        Constraint::Length(1),
        Constraint::Fill(1),
        Constraint::Length(1),
        Constraint::Length(1),
    ])
    .areas(frame.area());
    draw_header(frame, header, app);
    match app.screen {
        Screen::Catalog => draw_catalog(frame, body, &mut app.catalog),
        Screen::Anime => draw_anime(frame, body, app),
    }
    draw_status(frame, status, app);
    draw_keys(frame, keys, app);
    draw_popup(frame, app);
}

fn draw_header(frame: &mut Frame, area: Rect, app: &App) {
    let right = format!(
        "автопродовження: {} · ? довідка ",
        if app.autoplay { "так" } else { "ні" }
    );
    let [left_area, right_area] =
        Layout::horizontal([Constraint::Fill(1), Constraint::Length(width(&right))]).areas(area);
    let mut spans = vec![
        Span::styled(" AniTube ", Style::new().fg(Color::Black).bg(ACCENT).bold()),
        Span::raw(" "),
        Span::raw(app.catalog.source.title()),
    ];
    if app.screen == Screen::Anime
        && let Some(view) = &app.anime
    {
        spans.push(Span::styled(" › ", DIM));
        spans.push(Span::styled(view.title().to_string(), Style::new().bold()));
    }
    frame.render_widget(Line::from(spans), left_area);
    frame.render_widget(Line::styled(right, DIM).right_aligned(), right_area);
}

fn draw_catalog(frame: &mut Frame, area: Rect, catalog: &mut Catalog) {
    let [list_area, info_area] = if area.width >= 90 {
        Layout::horizontal([Constraint::Percentage(55), Constraint::Percentage(45)]).areas(area)
    } else {
        [area, Rect::default()]
    };
    catalog.viewport = usize::from(list_area.height.saturating_sub(2));
    let count = match (catalog.found, catalog.last_page) {
        (Some(found), _) => format!(" {} з {found} ", catalog.items.len()),
        (None, Some(last)) => format!(" стор. {} з {last} ", catalog.pages),
        (None, None) => format!(" {} ", catalog.items.len()),
    };
    let block = Block::bordered()
        .border_style(Style::new().fg(ACCENT))
        .title(format!(" {} ", catalog.source.title()))
        .title(Line::from(count).right_aligned());

    if catalog.items.is_empty() {
        let text = if let Some(err) = &catalog.error {
            error_text(err)
        } else if catalog.loading {
            Text::from("Завантаження…")
        } else {
            Text::from(catalog.notice.clone().unwrap_or_default())
        };
        frame.render_widget(
            Paragraph::new(text).wrap(Wrap { trim: true }).block(block),
            list_area,
        );
    } else {
        let mut items: Vec<ListItem> = catalog.items.iter().map(card_item).collect();
        if catalog.loading {
            items.push(ListItem::new(Line::styled("  завантаження…", DIM)));
        } else if let Some(err) = &catalog.error {
            items.push(ListItem::new(Line::styled(
                format!("  помилка: {err} (r — ще раз)"),
                Style::new().fg(Color::Red),
            )));
        }
        let list = List::new(items)
            .block(block)
            .highlight_style(SELECTED)
            .highlight_symbol("> ");
        frame.render_stateful_widget(list, list_area, &mut catalog.state);
    }

    if !info_area.is_empty() {
        let text = catalog
            .selected()
            .map(|card| details_text(&card.title, &card.fields, &card.description, card))
            .unwrap_or_default();
        frame.render_widget(
            Paragraph::new(text)
                .wrap(Wrap { trim: true })
                .block(Block::bordered().border_style(DIM).title(" Опис ")),
            info_area,
        );
    }
}

fn draw_anime(frame: &mut Frame, area: Rect, app: &mut App) {
    let playing = app
        .playback
        .as_ref()
        .map(|p| p.target.episode().url.clone());
    let watched = &app.watched;
    let Some(view) = app.anime.as_mut() else {
        return;
    };
    let [lists_area, info_area] = if area.height >= 18 {
        Layout::vertical([Constraint::Percentage(55), Constraint::Percentage(45)]).areas(area)
    } else {
        [area, Rect::default()]
    };

    if view.loading || view.error.is_some() || view.groups.is_empty() {
        let text = if let Some(err) = &view.error {
            error_text(err)
        } else if view.loading {
            Text::from("Завантаження…")
        } else {
            Text::from("На сторінці немає серій. o — відкрити сторінку в браузері")
        };
        frame.render_widget(
            Paragraph::new(text)
                .wrap(Wrap { trim: true })
                .block(pane_block(" Серії ".to_string(), true)),
            lists_area,
        );
    } else {
        let [groups_area, episodes_area] =
            Layout::horizontal([Constraint::Percentage(55), Constraint::Percentage(45)])
                .areas(lists_area);
        let groups: Vec<ListItem> = view
            .groups
            .iter()
            .map(|group| {
                let style = if group.playable() { Style::new() } else { DIM };
                let mut spans = vec![
                    Span::styled(group.label(), style),
                    Span::styled(format!("  {}", group.episodes.len()), DIM),
                ];
                if !group.playable() {
                    let note = if group.dead().is_some() {
                        "  не працює"
                    } else {
                        "  браузер"
                    };
                    spans.push(Span::styled(note, DIM));
                }
                ListItem::new(Line::from(spans))
            })
            .collect();
        let focused = view.focus == Pane::Groups;
        let list = List::new(groups)
            .block(pane_block(" Озвучка · студія · плеєр ".to_string(), focused))
            .highlight_style(highlight(focused))
            .highlight_symbol("> ");
        frame.render_stateful_widget(list, groups_area, &mut view.group_state);

        let episodes: Vec<ListItem> = view
            .group()
            .map(|group| {
                group
                    .episodes
                    .iter()
                    .map(|episode| {
                        let (mark, style) = if playing.as_deref() == Some(episode.url.as_str()) {
                            ("▶ ", Style::new().fg(Color::Green).bold())
                        } else if watched.contains(&episode.url) {
                            ("✓ ", DIM)
                        } else {
                            ("  ", Style::new())
                        };
                        ListItem::new(Line::from(vec![
                            Span::styled(mark, style),
                            Span::styled(episode.title.clone(), style),
                        ]))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let focused = view.focus == Pane::Episodes;
        let list = List::new(episodes)
            .block(pane_block(" Серії ".to_string(), focused))
            .highlight_style(highlight(focused))
            .highlight_symbol("> ");
        frame.render_stateful_widget(list, episodes_area, &mut view.episode_state);
    }

    if !info_area.is_empty() {
        let card = &view.card;
        let (fields, description) = match &view.details {
            Some(details) => (
                &details.fields,
                if details.description.is_empty() {
                    &card.description
                } else {
                    &details.description
                },
            ),
            None => (&card.fields, &card.description),
        };
        frame.render_widget(
            Paragraph::new(details_text(view.title(), fields, description, card))
                .wrap(Wrap { trim: true })
                .block(Block::bordered().border_style(DIM).title(" Опис ")),
            info_area,
        );
    }
}

fn draw_status(frame: &mut Frame, area: Rect, app: &App) {
    let right = app.playback.as_ref().map(|p| {
        let progress = p.progress.as_deref().unwrap_or("запуск…");
        format!("▶ {} · {progress} ", p.target.episode().title)
    });
    let right_width = right.as_deref().map_or(0, width);
    let [left_area, right_area] =
        Layout::horizontal([Constraint::Fill(1), Constraint::Length(right_width)]).areas(area);
    let left = if let Some(activity) = app.activity() {
        let spinner = SPINNER[(app.tick / 2) % SPINNER.len()];
        Line::from(vec![
            Span::styled(format!(" {spinner} "), Style::new().fg(ACCENT)),
            Span::raw(activity),
        ])
    } else if let Some(status) = &app.status {
        let style = if status.error {
            Style::new().fg(Color::Red)
        } else {
            Style::new()
        };
        Line::styled(format!(" {}", status.text), style)
    } else {
        Line::default()
    };
    frame.render_widget(left, left_area);
    if let Some(right) = right {
        frame.render_widget(
            Line::styled(right, Style::new().fg(Color::Green)).right_aligned(),
            right_area,
        );
    }
}

fn draw_keys(frame: &mut Frame, area: Rect, app: &App) {
    let keys: &[(&str, &str)] = match (&app.popup, app.screen) {
        (Some(Popup::Search(_)), _) => &[("Enter", "шукати"), ("Esc", "скасувати")],
        (Some(Popup::Genres(_) | Popup::Years(_)), _) => {
            &[("↑↓", "вибір"), ("Enter", "відкрити"), ("Esc", "закрити")]
        }
        (Some(Popup::Help), _) => &[("будь-яка клавіша", "закрити")],
        (None, Screen::Catalog) => &[
            ("Enter", "відкрити"),
            ("/", "пошук"),
            ("g", "жанри"),
            ("y", "роки"),
            ("n", "новинки"),
            ("o", "браузер"),
            ("?", "довідка"),
            ("q", "вихід"),
        ],
        (None, Screen::Anime) => &[
            ("Enter", "дивитися"),
            ("Tab", "панель"),
            ("o", "браузер"),
            ("a", "автопродовження"),
            ("x", "стоп"),
            ("Esc", "назад"),
            ("q", "вихід"),
        ],
    };
    let spans: Vec<Span> = keys
        .iter()
        .flat_map(|(key, action)| {
            [
                Span::styled(format!(" {key}"), Style::new().fg(ACCENT).bold()),
                Span::styled(format!(" {action} "), DIM),
            ]
        })
        .collect();
    frame.render_widget(Line::from(spans), area);
}

fn draw_popup(frame: &mut Frame, app: &mut App) {
    let area = frame.area();
    match &mut app.popup {
        None => {}
        Some(Popup::Help) => draw_help(frame, area),
        Some(Popup::Search(query)) => {
            let rect = centered(area, 60, 3);
            let block = Block::bordered()
                .title(" Пошук аніме ")
                .border_style(Style::new().fg(ACCENT));
            let inner = block.inner(rect);
            // Довгий запит прокручується: видно кінець, де курсор.
            let max = inner.width.saturating_sub(1);
            let mut shown = query.as_str();
            while width(shown) > max {
                let next = shown.char_indices().nth(1).map_or(shown.len(), |(i, _)| i);
                shown = &shown[next..];
            }
            frame.render_widget(Clear, rect);
            frame.render_widget(Paragraph::new(shown).block(block), rect);
            frame.set_cursor_position((inner.x + width(shown), inner.y));
        }
        Some(Popup::Genres(state)) => draw_menu(frame, area, " Жанри ", &app.genres, state),
        Some(Popup::Years(state)) => draw_menu(frame, area, " Роки ", &app.years, state),
    }
}

fn draw_menu(frame: &mut Frame, area: Rect, title: &str, links: &[Link], state: &mut ListState) {
    let height = (links.len() as u16 + 2).min(area.height.saturating_sub(4)).max(3);
    let rect = centered(area, 34, height);
    let items: Vec<ListItem> = links
        .iter()
        .map(|link| ListItem::new(link.name.as_str()))
        .collect();
    let list = List::new(items)
        .block(
            Block::bordered()
                .title(title)
                .border_style(Style::new().fg(ACCENT)),
        )
        .highlight_style(SELECTED)
        .highlight_symbol("> ");
    frame.render_widget(Clear, rect);
    frame.render_stateful_widget(list, rect, state);
}

fn draw_help(frame: &mut Frame, area: Rect) {
    let key_width = HELP.iter().map(|(key, _)| width(key)).max().unwrap_or(0) + 2;
    let lines: Vec<Line> = HELP
        .iter()
        .map(|(key, action)| {
            if key.is_empty() {
                Line::styled(*action, Style::new().fg(ACCENT).bold())
            } else {
                let pad = " ".repeat(usize::from(key_width) - usize::from(width(key)));
                Line::from(vec![
                    Span::styled(format!("  {key}{pad}"), LABEL),
                    Span::raw(*action),
                ])
            }
        })
        .collect();
    let rect = centered(area, 76, lines.len() as u16 + 2);
    frame.render_widget(Clear, rect);
    frame.render_widget(
        Paragraph::new(lines).block(
            Block::bordered()
                .title(" Довідка ")
                .border_style(Style::new().fg(ACCENT)),
        ),
        rect,
    );
}

fn card_item(card: &Card) -> ListItem<'static> {
    let meta: Vec<&str> = [card.field("Рік"), card.field("Серій").map(short_episodes)]
        .into_iter()
        .flatten()
        .collect();
    let mut spans = vec![Span::raw(card.title.clone())];
    if !meta.is_empty() {
        spans.push(Span::styled(format!("  {}", meta.join(" · ")), DIM));
    }
    ListItem::new(Line::from(spans))
}

/// «5 з 12 (23 хв.)» → «5 з 12».
fn short_episodes(value: &str) -> &str {
    value.split(" (").next().unwrap_or(value).trim()
}

fn details_text(
    title: &str,
    fields: &[(String, String)],
    description: &str,
    card: &Card,
) -> Text<'static> {
    let mut lines = vec![Line::styled(
        title.to_string(),
        Style::new().fg(ACCENT).bold(),
    )];
    let badges: Vec<String> = [
        card.age.clone(),
        card.rating.as_ref().map(|r| format!("рейтинг {r}")),
    ]
    .into_iter()
    .flatten()
    .collect();
    if !badges.is_empty() {
        lines.push(Line::styled(badges.join(" · "), DIM));
    }
    for (name, value) in fields {
        lines.push(Line::from(vec![
            Span::styled(format!("{name}: "), LABEL),
            Span::raw(value.clone()),
        ]));
    }
    if let Some(added) = &card.added {
        lines.push(Line::styled(added.clone(), Style::new().fg(Color::Green)));
    }
    if !description.is_empty() {
        lines.push(Line::default());
        lines.push(Line::raw(description.to_string()));
    }
    Text::from(lines)
}

fn error_text(err: &str) -> Text<'static> {
    Text::from(vec![
        Line::styled(format!("Помилка: {err}"), Style::new().fg(Color::Red)),
        Line::default(),
        Line::raw("r — спробувати ще раз"),
    ])
}

fn pane_block(title: String, focused: bool) -> Block<'static> {
    Block::bordered()
        .title(title)
        .border_style(if focused { Style::new().fg(ACCENT) } else { DIM })
}

fn highlight(focused: bool) -> Style {
    if focused {
        SELECTED
    } else {
        Style::new().add_modifier(Modifier::BOLD)
    }
}

fn centered(area: Rect, width: u16, height: u16) -> Rect {
    let width = width.min(area.width);
    let height = height.min(area.height);
    Rect {
        x: area.x + (area.width - width) / 2,
        y: area.y + (area.height - height) / 2,
        width,
        height,
    }
}

/// Ширина рядка в клітинках термінала.
fn width(s: &str) -> u16 {
    u16::try_from(Line::raw(s).width()).unwrap_or(u16::MAX)
}
