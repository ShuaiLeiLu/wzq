mod accounts;
mod auth;
mod ddz;
mod game;
mod go;
mod history;
mod junqi;
mod points;
mod prediction;
mod ranking;
mod rapfi;
mod rewards;
mod xiangqi;

use std::{
    convert::Infallible,
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::Duration,
};

use axum::{
    Form, Json, Router,
    body::Body,
    extract::{ConnectInfo, DefaultBodyLimit, Query, Request, State},
    http::{HeaderMap, HeaderValue, StatusCode, header},
    middleware::{self, Next},
    response::{
        IntoResponse, Response, Sse,
        sse::{Event, KeepAlive},
    },
    routing::{get, post},
};
use serde::Deserialize;
use serde_json::{Value, json};

use auth::{ApiError, AuthResult, Sub2Api};
use game::{ACCOUNT_SECONDS, Challenge, Store};
use ranking::{Leaderboard, Standings};

const COOKIE: &str = "__Host-yijian-account";
const SSO_SKIP_COOKIE: &str = "__Host-yijian-sso-skip";
const EXPIRED: ApiError = ApiError(StatusCode::UNAUTHORIZED, "连接已过期，请刷新后重试。");

#[derive(Clone)]
struct App {
    store: Arc<Mutex<Store>>,
    auth: Sub2Api,
    leaderboard: Leaderboard,
    archive: history::Archive,
}

fn cookie_value<'a>(headers: &'a HeaderMap, target: &str) -> Option<&'a str> {
    headers
        .get(header::COOKIE)?
        .to_str()
        .ok()?
        .split(';')
        .find_map(|value| {
            let (name, value) = value.trim().split_once('=')?;
            (name == target).then_some(value)
        })
}

fn cookie(headers: &HeaderMap) -> Option<&str> {
    cookie_value(headers, COOKIE)
}

fn player_token(headers: &HeaderMap) -> Option<&str> {
    headers
        .get(header::AUTHORIZATION)?
        .to_str()
        .ok()?
        .strip_prefix("Bearer ")
}

fn set_cookie(response: &mut Response, name: &str, value: &str, seconds: u64) {
    let cookie =
        format!("{name}={value}; Path=/; Max-Age={seconds}; HttpOnly; Secure; SameSite=Lax");
    response.headers_mut().append(
        header::SET_COOKIE,
        HeaderValue::from_str(&cookie).expect("valid cookie"),
    );
}

fn set_account_cookie(response: &mut Response, token: &str, seconds: u64) {
    set_cookie(response, COOKIE, token, seconds);
}

fn account_response(token: &str, seconds: u64) -> Response {
    let mut response = Json(json!({"ok": true})).into_response();
    set_account_cookie(&mut response, token, seconds);
    response
}

fn session_write_error(error: std::io::Error) -> ApiError {
    eprintln!("saving local account session: {error}");
    ApiError(
        StatusCode::SERVICE_UNAVAILABLE,
        "暂时无法保存登录状态，请稍后再试。",
    )
}

async fn request_headers(request: Request, next: Next) -> Response {
    let api = request.uri().path().starts_with("/api/");
    if api
        && request
            .headers()
            .get("sec-fetch-site")
            .is_some_and(|value| value == "cross-site")
    {
        return ApiError(StatusCode::FORBIDDEN, "请直接打开游戏页面。").into_response();
    }
    let mut response = next.run(request).await;
    let headers = response.headers_mut();
    headers.insert("referrer-policy", HeaderValue::from_static("no-referrer"));
    headers.insert(
        "x-content-type-options",
        HeaderValue::from_static("nosniff"),
    );
    if api && !headers.contains_key(header::CACHE_CONTROL) {
        headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    }
    response
}

async fn session(
    State(app): State<App>,
    headers: HeaderMap,
    Json(data): Json<Value>,
) -> Json<Value> {
    let token = app
        .store
        .lock()
        .unwrap()
        .session(data["token"].as_str(), cookie(&headers));
    Json(json!({ "token": token }))
}

async fn leaderboard(
    State(app): State<App>,
    headers: HeaderMap,
) -> Result<Json<Standings>, ApiError> {
    let viewer = app.store.lock().unwrap().account_id(cookie(&headers));
    app.leaderboard
        .standings(viewer)
        .await
        .map(Json)
        .map_err(|error| {
            eprintln!("leaderboard read failed: {error}");
            ApiError(
                StatusCode::SERVICE_UNAVAILABLE,
                "暂时无法读取今日排行榜，请稍后再试。",
            )
        })
}

async fn action(
    State(app): State<App>,
    headers: HeaderMap,
    Json(data): Json<Value>,
) -> Result<Json<Value>, ApiError> {
    let token = player_token(&headers).ok_or(EXPIRED)?;
    let mut store = app.store.lock().unwrap();
    if !store.authorized(token, cookie(&headers)) {
        return Err(EXPIRED);
    }
    if !store.online(token) {
        return Err(ApiError(StatusCode::CONFLICT, "正在重新连接棋室，请稍候。"));
    }
    match store.command(token, &data) {
        Ok(room) => store.publish(room.as_deref()),
        Err(message) => {
            if message == "落子时间已用完。" {
                store.publish(None);
            }
            return Err(ApiError(StatusCode::BAD_REQUEST, message));
        }
    }
    Ok(Json(json!({"ok": true})))
}

struct Connection {
    app: App,
    player: String,
    id: u64,
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.app
            .store
            .lock()
            .unwrap()
            .disconnect(&self.player, self.id);
    }
}

#[derive(Deserialize)]
struct Subscriber {
    token: Option<String>,
}

async fn events(
    State(app): State<App>,
    headers: HeaderMap,
    Query(query): Query<Subscriber>,
) -> Response {
    let token = query.token.unwrap_or_default();
    let connection = {
        let mut store = app.store.lock().unwrap();
        store
            .authorized(&token, cookie(&headers))
            .then(|| store.connect(&token))
    };
    let connection = connection.map(|(id, receiver)| {
        (
            Connection {
                app,
                player: token,
                id,
            },
            receiver,
        )
    });
    let stream = async_stream::stream! {
        if let Some((_connection, mut receiver)) = connection {
            loop {
                let data = receiver.borrow_and_update().clone();
                yield Ok::<_, Infallible>(Event::default().data(data));
                if receiver.changed().await.is_err() { break; }
            }
        } else {
            yield Ok(Event::default().event("expired").data("{}"));
        }
    };
    let mut response = Sse::new(stream)
        .keep_alive(
            KeepAlive::new()
                .interval(Duration::from_secs(15))
                .text("keep-alive"),
        )
        .into_response();
    response.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("no-cache, no-transform"),
    );
    response
        .headers_mut()
        .insert("x-accel-buffering", HeaderValue::from_static("no"));
    response
}

enum SignIn {
    Password(String, String),
    Totp(String),
}

fn trusted_proxy_peer(ip: std::net::IpAddr) -> bool {
    match ip {
        std::net::IpAddr::V4(ip) => ip.is_loopback() || ip.is_private(),
        std::net::IpAddr::V6(ip) => {
            ip.is_loopback()
                || (ip.segments()[0] & 0xfe00) == 0xfc00
                || ip
                    .to_ipv4_mapped()
                    .is_some_and(|ip| ip.is_loopback() || ip.is_private())
        }
    }
}

fn can_sign_in(peer: SocketAddr, headers: &HeaderMap) -> bool {
    let local = peer.ip().is_loopback()
        || matches!(peer.ip(), std::net::IpAddr::V6(ip) if ip.to_ipv4_mapped().is_some_and(|ip| ip.is_loopback()));
    let loopback_host = headers
        .get(header::HOST)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse::<axum::http::uri::Authority>().ok())
        .is_some_and(|host| matches!(host.host(), "localhost" | "127.0.0.1" | "[::1]"));
    // A loopback URL published by Docker reaches the service through its bridge.
    let local_browser = headers
        .get("sec-fetch-site")
        .is_some_and(|site| site == "same-origin" || site == "same-site");
    let https_proxy = trusted_proxy_peer(peer.ip())
        && headers
            .get("x-forwarded-proto")
            .and_then(|value| value.to_str().ok())
            .is_some_and(|proto| proto.eq_ignore_ascii_case("https"));
    (loopback_host && (local || local_browser)) || https_proxy
}

async fn login(
    State(app): State<App>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(data): Json<Value>,
) -> Result<Response, ApiError> {
    let email = data["email"].as_str().unwrap_or_default().trim();
    let password = data["password"].as_str().unwrap_or_default();
    let valid_email = email
        .split_once('@')
        .is_some_and(|(left, right)| !left.is_empty() && !right.is_empty() && !right.contains('@'));
    if !valid_email
        || email.len() > 254
        || email.chars().any(char::is_whitespace)
        || password.is_empty()
        || password.len() > 4000
    {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "请输入有效的邮箱和密码。",
        ));
    }
    sign_in(
        app,
        peer,
        headers,
        SignIn::Password(email.into(), password.into()),
    )
    .await
}

async fn totp(
    State(app): State<App>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(data): Json<Value>,
) -> Result<Response, ApiError> {
    let code = data["code"]
        .as_str()
        .filter(|value| value.len() == 6 && value.bytes().all(|b| b.is_ascii_digit()))
        .ok_or(ApiError(StatusCode::BAD_REQUEST, "请输入 6 位验证码。"))?;
    sign_in(app, peer, headers, SignIn::Totp(code.into())).await
}

async fn sign_in(
    app: App,
    peer: SocketAddr,
    headers: HeaderMap,
    input: SignIn,
) -> Result<Response, ApiError> {
    if !can_sign_in(peer, &headers) {
        return Err(ApiError(
            StatusCode::FORBIDDEN,
            "请通过线上 HTTPS 地址登录。",
        ));
    }
    let token = player_token(&headers).ok_or(EXPIRED)?;
    let cookie = cookie(&headers);
    let challenge = {
        let mut store = app.store.lock().unwrap();
        if !store.authorized(token, cookie) || !store.online(token) {
            return Err(EXPIRED);
        }
        let now = store.now();
        let player = store.players.get_mut(token).expect("validated player");
        if player.signing_in {
            return Err(ApiError(StatusCode::CONFLICT, "正在验证，请稍候。"));
        }
        let challenge = match &input {
            SignIn::Password(..) => {
                player.challenge = None;
                None
            }
            SignIn::Totp(_) => {
                let Some(challenge) = player
                    .challenge
                    .as_mut()
                    .filter(|value| now < value.expires && value.attempts < 5)
                else {
                    player.challenge = None;
                    return Err(ApiError(StatusCode::GONE, "二次验证已过期，请重新登录。"));
                };
                challenge.attempts += 1;
                Some(challenge.token.clone())
            }
        };
        player.signing_in = true;
        challenge
    };

    struct SignInGuard<'a> {
        store: &'a Mutex<Store>,
        player: &'a str,
    }
    impl Drop for SignInGuard<'_> {
        fn drop(&mut self) {
            if let Some(player) = self.store.lock().unwrap().players.get_mut(self.player) {
                player.signing_in = false;
            }
        }
    }
    let _guard = SignInGuard {
        store: &app.store,
        player: token,
    };
    let result = match input {
        SignIn::Password(email, password) => app.auth.login(&email, &password).await,
        SignIn::Totp(code) => {
            app.auth
                .totp(challenge.as_deref().expect("validated challenge"), &code)
                .await
        }
    };
    let mut store = app.store.lock().unwrap();
    if !store.authorized(token, cookie) {
        return Err(EXPIRED);
    }
    match result? {
        AuthResult::Challenge(challenge) => {
            let expiry = store.now() + 180_000;
            store
                .players
                .get_mut(token)
                .expect("validated player")
                .challenge = Some(Challenge {
                token: challenge,
                expires: expiry,
                attempts: 0,
            });
            Ok(Json(json!({"requiresTotp": true})).into_response())
        }
        AuthResult::Account(profile) => {
            store
                .players
                .get_mut(token)
                .expect("validated player")
                .challenge = None;
            let account = store
                .establish_account(Some(token), cookie, profile)
                .map_err(session_write_error)?;
            Ok(account_response(&account, ACCOUNT_SECONDS))
        }
    }
}

async fn logout(State(app): State<App>, headers: HeaderMap) -> Result<Response, ApiError> {
    let token = player_token(&headers).ok_or(EXPIRED)?;
    let mut store = app.store.lock().unwrap();
    let cookie = cookie(&headers);
    if !store.authorized(token, cookie) {
        return Err(EXPIRED);
    }
    let player = store.players.get_mut(token).expect("validated player");
    if player.signing_in {
        return Err(ApiError(StatusCode::CONFLICT, "正在验证，请稍候。"));
    }
    player.challenge = None;
    if cookie
        .map(|value| store.revoke_account(value))
        .transpose()
        .map_err(session_write_error)?
        .unwrap_or(false)
    {
        store.publish(None);
    }
    Ok(account_response("", 0))
}

#[derive(Deserialize)]
struct SsoForm {
    #[serde(default)]
    token: String,
    #[serde(default)]
    next: String,
}

fn sanitize_next(raw: &str) -> String {
    let (path, query) = raw.split_once('?').unwrap_or((raw, ""));
    let path = match path {
        "/" | "/wzq" | "/go" | "/xiangqi" | "/junqi" | "/ddz" | "/rewards" | "/admin" => path,
        _ => "/",
    };
    let mut room = None;
    let mut watch = false;
    for pair in query.split('&') {
        let Some((key, value)) = pair.split_once('=') else {
            continue;
        };
        match key {
            "room" if value.len() == 4 && value.bytes().all(|c| c.is_ascii_digit()) => {
                room = Some(value);
            }
            "view" if value == "watch" => watch = true,
            _ => (),
        }
    }
    let mut out = path.to_owned();
    if let Some(room) = room {
        out.push_str("?room=");
        out.push_str(room);
        if watch {
            out.push_str("&view=watch");
        }
    }
    out
}

async fn sso_login(
    State(app): State<App>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Form(form): Form<SsoForm>,
) -> Result<Response, ApiError> {
    let trusted_origin = can_sign_in(peer, &headers)
        && headers
            .get(header::ORIGIN)
            .and_then(|value| value.to_str().ok())
            .is_some_and(|origin| app.auth.is_issuer_page(origin));
    if !trusted_origin {
        return Err(ApiError(StatusCode::FORBIDDEN, "请从智算页面发起登录。"));
    }
    let next = sanitize_next(&form.next);
    let previous = cookie(&headers);
    let credential = form.token.trim();
    let mut new_cookie = None;
    let mut skip_sso = false;
    if !credential.is_empty() && credential.len() <= 8192 {
        match app.auth.verified_profile(credential).await {
            Ok(profile) => {
                let mut store = app.store.lock().unwrap();
                if store.account_profile(previous) != Some(&profile) {
                    match store.establish_account(None, previous, profile) {
                        Ok(token) => new_cookie = Some((token, ACCOUNT_SECONDS)),
                        Err(error) => {
                            session_write_error(error);
                            skip_sso = true;
                        }
                    }
                }
            }
            Err(error) if error.0 == StatusCode::UNAUTHORIZED => {
                if let Some(cookie) = previous {
                    let mut store = app.store.lock().unwrap();
                    match store.revoke_account(cookie) {
                        Ok(true) => store.publish(None),
                        Ok(false) => (),
                        Err(error) => {
                            session_write_error(error);
                        }
                    }
                    new_cookie = Some((String::new(), 0));
                }
                skip_sso = true;
            }
            Err(_) => skip_sso = true,
        }
    } else {
        skip_sso = true;
    }
    let mut response = game_redirect(&next);
    if let Some((token, ttl)) = new_cookie {
        set_account_cookie(&mut response, &token, ttl);
    }
    if skip_sso {
        set_cookie(&mut response, SSO_SKIP_COOKIE, "1", 30);
    } else if cookie_value(&headers, SSO_SKIP_COOKIE).is_some() {
        set_cookie(&mut response, SSO_SKIP_COOKIE, "", 0);
    }
    Ok(response)
}

// Sub2API's custom menu navigates the iframe with a user access token.
// Exchange it on the entry request, before any game HTML or assets are served.
async fn page(
    State(app): State<App>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    method: axum::http::Method,
    uri: axum::http::Uri,
    Query(query): Query<std::collections::HashMap<String, String>>,
) -> Response {
    let previous = cookie(&headers);
    let skip_sso = cookie_value(&headers, SSO_SKIP_COOKIE).is_some();
    let navigation = method == axum::http::Method::GET
        && headers
            .get("sec-fetch-mode")
            .is_some_and(|value| value == "navigate");
    let document = navigation
        && headers
            .get("sec-fetch-dest")
            .is_some_and(|value| value == "document");
    let Some(credential) = query.get("token") else {
        if document
            && !skip_sso
            && !query.contains_key("guest")
            && headers
                .get(header::HOST)
                .is_some_and(|host| host == "wzq.zhisuanapi.cn")
            && can_sign_in(peer, &headers)
            && app.store.lock().unwrap().account_id(previous).is_none()
        {
            let next = sanitize_next(uri.path_and_query().map(|pq| pq.as_str()).unwrap_or("/"));
            return game_redirect(app.auth.sso_bridge(&next).as_str());
        }
        let mut response = asset(
            "text/html; charset=utf-8",
            include_bytes!("../public/index.html"),
        );
        if skip_sso {
            set_cookie(&mut response, SSO_SKIP_COOKIE, "", 0);
        }
        return response;
    };
    // Preserve game invitations, never arbitrary redirects or issuer parameters.
    let mut params = Vec::new();
    if let Some(room) = query
        .get("room")
        .filter(|s| s.len() == 4 && s.bytes().all(|c| c.is_ascii_digit()))
    {
        params.push(format!("room={room}"));
        if query.get("view").is_some_and(|view| view == "watch") {
            params.push("view=watch".into());
        }
    }
    let iframe = navigation && headers.get("sec-fetch-dest").is_some_and(|v| v == "iframe");
    let trusted_entry = (document || iframe)
        && can_sign_in(peer, &headers)
        && headers
            .get(header::REFERER)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|r| app.auth.is_issuer_page(r));
    let mut new_cookie = None;
    if trusted_entry && !credential.is_empty() && credential.len() <= 8192 {
        match app.auth.verified_profile(credential).await {
            Ok(profile) => {
                let mut store = app.store.lock().unwrap();
                if store.account_profile(previous) != Some(&profile) {
                    match store.establish_account(None, previous, profile) {
                        Ok(token) => new_cookie = Some((token, ACCOUNT_SECONDS)),
                        Err(error) => {
                            session_write_error(error);
                            params.push("signin=unavailable".into());
                        }
                    }
                }
            }
            Err(error) if error.0 == StatusCode::UNAUTHORIZED => {
                if let Some(cookie) = previous {
                    let mut store = app.store.lock().unwrap();
                    match store.revoke_account(cookie) {
                        Ok(true) => store.publish(None),
                        Ok(false) => (),
                        Err(error) => {
                            session_write_error(error);
                        }
                    }
                    new_cookie = Some((String::new(), 0));
                }
                params.push("signin=expired".into());
            }
            Err(_) => params.push("signin=unavailable".into()),
        }
    } else if app.store.lock().unwrap().account_id(previous).is_none() {
        // Sub2API's new-tab link uses noreferrer. Bounce through the same-origin
        // SSO bridge so the standalone tab signs in directly without staying embedded.
        if document
            && !headers.contains_key(header::REFERER)
            && query
                .get("src_url")
                .is_some_and(|source| app.auth.is_game_menu(source))
        {
            let next = sanitize_next(uri.path_and_query().map(|pq| pq.as_str()).unwrap_or("/"));
            return game_redirect(app.auth.sso_bridge(&next).as_str());
        }
        params.push("signin=issuer".into());
    }
    let mut path = uri.path().to_owned();
    if !params.is_empty() {
        path.push('?');
        path.push_str(&params.join("&"));
    }
    let mut response = game_redirect(&path);
    if let Some((token, ttl)) = new_cookie {
        set_account_cookie(&mut response, &token, ttl);
    }
    response
}

fn game_redirect(url: &str) -> Response {
    let mut response = axum::response::Redirect::to(url).into_response();
    response
        .headers_mut()
        .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

fn asset(content_type: &'static str, body: &'static [u8]) -> Response {
    (
        [
            (header::CONTENT_TYPE, content_type),
            (header::CACHE_CONTROL, "no-cache"),
        ],
        Body::from(body),
    )
        .into_response()
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    go::check_engine()?;
    xiangqi::check_engine()?;
    let address = std::env::var("HOST").unwrap_or_else(|_| "0.0.0.0".into());
    let port = std::env::var("PORT")
        .unwrap_or_else(|_| "3000".into())
        .parse::<u16>()?;
    let mut store = Store::new();
    let archive = history::Archive::open()?;
    store.accounts = accounts::Accounts::open(archive.sessions_dir())?;
    for (profile, issued_at) in store.accounts.active_profiles() {
        archive.register_account(profile, issued_at);
    }
    store.archive = Some(archive.clone());
    let app = App {
        store: Arc::new(Mutex::new(store)),
        auth: Sub2Api::new()?,
        leaderboard: Leaderboard::new()?,
        archive: archive.clone(),
    };
    tokio::spawn(archive.sync(app.leaderboard.clone()));
    let model = prediction::Predictor::from_env().unwrap_or_else(|error| {
        eprintln!("gomoku prediction configuration: {error}");
        None
    });
    tokio::spawn(prediction::run(
        app.store.clone(),
        model,
        rapfi::Rapfi::installed(),
    ));
    let champion_app = app.clone();
    tokio::spawn(async move {
        let mut refresh = tokio::time::interval(Duration::from_secs(15));
        refresh.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut unavailable = false;
        loop {
            refresh.tick().await;
            match champion_app.leaderboard.yesterday_champion().await {
                Ok(champion) => {
                    champion_app.store.lock().unwrap().set_champion(champion);
                    unavailable = false;
                }
                Err(error) => {
                    if !unavailable {
                        eprintln!("yesterday's champion is unavailable: {error}");
                    }
                    unavailable = true;
                }
            }
        }
    });
    let store = app.store.clone();
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_millis(100));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tick.tick().await;
            store.lock().unwrap().tick();
        }
    });
    let routes = Router::new()
        .route("/", get(page))
        .route("/wzq", get(page))
        .route("/go", get(page))
        .route("/junqi", get(page))
        .route(
            "/junqi.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/junqi.js"),
                )
            }),
        )
        .route(
            "/licenses/junqi",
            get(|| async { format!("{}\n\n{}\n{}", junqi::SOURCE, junqi::NOTICE, junqi::LICENSE) }),
        )
        .route("/xiangqi", get(page))
        .route(
            "/xiangqi.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/xiangqi.js"),
                )
            }),
        )
        .route(
            "/licenses/xiangqi",
            get(|| async { format!("xiangqi.js\n{}\n\n{}", xiangqi::SOURCE, xiangqi::LICENSE) }),
        )
        .route("/rewards", get(page))
        .route("/admin", get(page))
        .route(
            "/points.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/points.js"),
                )
            }),
        )
        .route(
            "/rewards.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/rewards.js"),
                )
            }),
        )
        .route("/api/rewards", get(rewards::catalog))
        .route("/api/rewards/orders", get(rewards::orders))
        .route("/api/rewards/redeem", post(rewards::redeem))
        .route(
            "/api/admin/prizes",
            get(rewards::admin_catalog).post(rewards::save),
        )
        .route("/api/admin/orders", get(rewards::admin_orders))
        .route("/api/admin/fulfill", post(rewards::fulfill))
        .route("/api/points/rules", get(points::rules))
        .route("/api/admin/points/rules", post(points::save_rule))
        .route("/api/admin/points/users", get(points::users))
        .route(
            "/api/admin/points/users/{id}/adjustments",
            get(points::adjustments).post(points::adjust),
        )
        .route(
            "/api/admin/score-reviews",
            get(rewards::score_reviews).post(rewards::review_score),
        )
        .route(
            "/licenses/gamenest",
            get(|| async {
                asset(
                    "text/plain; charset=utf-8",
                    concat!(
                        "GameNest · games/go9.js · 2088a9d635b9111f6b33c3d2ccd59935230b9aea\n",
                        "https://github.com/absswds/GameNest\n\n",
                        include_str!("go/gamenest/LICENSE"),
                        "\n",
                        include_str!("go/gamenest/NOTICE"),
                        "\n",
                        include_str!("go/RUNTIME-LICENSES")
                    )
                    .as_bytes(),
                )
            }),
        )
        .route("/ddz", get(page))
        .route(
            "/ddz-fx.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/ddz-fx.js"),
                )
            }),
        )
        .route(
            "/go.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/go.js"),
                )
            }),
        )
        .route(
            "/ddz.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/ddz.js"),
                )
            }),
        )
        .route(
            "/app.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/app.js"),
                )
            }),
        )
        .route(
            "/style.css",
            get(|| async {
                asset(
                    "text/css; charset=utf-8",
                    include_bytes!("../public/style.css"),
                )
            }),
        )
        .route(
            "/winrate.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/winrate.js"),
                )
            }),
        )
        .route("/favicon.ico", get(|| async { StatusCode::NO_CONTENT }))
        .route("/healthz", get(|| async { Json(json!({"ok": true})) }))
        .route("/api/session", post(session))
        .route("/api/history", get(history::list))
        .route("/api/history/{id}", get(history::detail))
        .route(
            "/history.js",
            get(|| async {
                asset(
                    "text/javascript; charset=utf-8",
                    include_bytes!("../public/history.js"),
                )
            }),
        )
        .route("/api/leaderboard", get(leaderboard))
        .route("/api/ddz/leaderboard", get(leaderboard))
        .route("/api/events", get(events))
        .route("/api/action", post(action))
        .route("/api/auth/login", post(login))
        .route("/api/auth/totp", post(totp))
        .route("/api/auth/logout", post(logout))
        .route("/api/auth/sso", post(sso_login))
        .fallback(|| async { ApiError(StatusCode::NOT_FOUND, "页面不存在。") })
        .layer(DefaultBodyLimit::max(8192))
        .layer(middleware::from_fn(request_headers))
        .with_state(app);
    let listener = tokio::net::TcpListener::bind((address.as_str(), port)).await?;
    println!(
        "弈间五子棋 · http://localhost:{}",
        listener.local_addr()?.port()
    );
    axum::serve(
        listener,
        routes.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn headers_with(pairs: &[(&str, &str)]) -> HeaderMap {
        let mut headers = HeaderMap::new();
        for (name, value) in pairs {
            headers.insert(
                axum::http::HeaderName::from_bytes(name.as_bytes()).unwrap(),
                HeaderValue::from_str(value).unwrap(),
            );
        }
        headers
    }

    #[test]
    fn allows_https_from_loopback_and_private_bridge_proxies() {
        let https = headers_with(&[
            ("host", "wzq.zhisuanapi.cn"),
            ("x-forwarded-proto", "https"),
        ]);
        assert!(can_sign_in("127.0.0.1:40000".parse().unwrap(), &https));
        assert!(can_sign_in("172.18.0.2:40000".parse().unwrap(), &https));
        assert!(can_sign_in("10.0.0.5:40000".parse().unwrap(), &https));
        assert!(can_sign_in(
            "[::ffff:172.18.0.2]:40000".parse().unwrap(),
            &https
        ));
        assert!(can_sign_in("[fd00::2]:40000".parse().unwrap(), &https));
    }

    #[test]
    fn rejects_public_peers_and_plain_http_from_bridge() {
        let https = headers_with(&[
            ("host", "wzq.zhisuanapi.cn"),
            ("x-forwarded-proto", "https"),
        ]);
        assert!(!can_sign_in("203.0.113.10:40000".parse().unwrap(), &https));
        assert!(!can_sign_in("[2001:db8::1]:40000".parse().unwrap(), &https));

        let http = headers_with(&[("host", "wzq.zhisuanapi.cn"), ("x-forwarded-proto", "http")]);
        assert!(!can_sign_in("172.18.0.2:40000".parse().unwrap(), &http));

        let no_proto = headers_with(&[("host", "wzq.zhisuanapi.cn")]);
        assert!(!can_sign_in("172.18.0.2:40000".parse().unwrap(), &no_proto));
    }

    #[test]
    fn keeps_loopback_development_sign_in_working() {
        let local = headers_with(&[("host", "localhost:3000")]);
        assert!(can_sign_in("127.0.0.1:40000".parse().unwrap(), &local));

        let docker_local = headers_with(&[
            ("host", "localhost:3000"),
            ("sec-fetch-site", "same-origin"),
        ]);
        assert!(can_sign_in(
            "172.18.0.1:40000".parse().unwrap(),
            &docker_local
        ));
    }

    #[test]
    fn sanitizes_sso_next_paths_and_invitation_params() {
        assert_eq!(sanitize_next("/"), "/");
        assert_eq!(sanitize_next("/wzq"), "/wzq");
        assert_eq!(sanitize_next("/ddz?room=1234"), "/ddz?room=1234");
        assert_eq!(
            sanitize_next("/go?room=5678&view=watch&token=leak"),
            "/go?room=5678&view=watch"
        );
        assert_eq!(sanitize_next("/wzq?room=abc&view=watch"), "/wzq");
        assert_eq!(sanitize_next("https://evil.example/wzq"), "/");
        assert_eq!(sanitize_next("//evil.example/wzq"), "/");
        assert_eq!(sanitize_next("/unknown?room=1234"), "/?room=1234");
    }

    #[test]
    fn builds_encoded_sso_bridge_urls() {
        let auth = Sub2Api::new().unwrap();
        assert_eq!(
            auth.sso_bridge("/wzq?room=1234&view=watch").as_str(),
            "https://zhisuanapi.cn/wzq-sso?next=%2Fwzq%3Froom%3D1234%26view%3Dwatch"
        );
    }
}
