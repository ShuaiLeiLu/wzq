use axum::{
    Json,
    extract::{Query, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{App, auth::ApiError, cookie};

fn viewer(app: &App, headers: &HeaderMap) -> Option<u64> {
    app.store.lock().unwrap().account_id(cookie(headers))
}

fn member(app: &App, headers: &HeaderMap) -> Result<u64, ApiError> {
    viewer(app, headers).ok_or(ApiError(StatusCode::UNAUTHORIZED, "请先登录智算账号。"))
}

pub(crate) fn admin(app: &App, headers: &HeaderMap) -> Result<u64, ApiError> {
    let store = app.store.lock().unwrap();
    let profile = store.account_profile(cookie(headers)).ok_or(ApiError(
        StatusCode::UNAUTHORIZED,
        "请先登录智算管理员账号。",
    ))?;
    profile.admin.then_some(profile.id).ok_or(ApiError(
        StatusCode::FORBIDDEN,
        "当前账号没有后台管理权限。",
    ))
}

pub(crate) async fn rpc(app: &App, path: &str, data: Value) -> Result<Value, ApiError> {
    let unavailable = ApiError(
        StatusCode::SERVICE_UNAVAILABLE,
        "积分服务暂时不可用，请稍后重试。",
    );
    let response = app.leaderboard.rpc(path, data).await.map_err(|err| {
        eprintln!("points RPC {path}: {err}");
        ApiError(
            StatusCode::SERVICE_UNAVAILABLE,
            "积分服务暂时不可用，请稍后重试。",
        )
    })?;
    response.json().await.map_err(|_| unavailable)
}

async fn prizes(app: &App, user: Option<u64>, manage: bool) -> Result<Json<Value>, ApiError> {
    let data = rpc(
        app,
        "/rpc/prize_catalog",
        json!({"p_user":user, "p_admin":manage}),
    )
    .await?;
    Ok(Json(data))
}

pub async fn catalog(State(app): State<App>, headers: HeaderMap) -> Result<Json<Value>, ApiError> {
    prizes(&app, viewer(&app, &headers), false).await
}

pub async fn admin_catalog(
    State(app): State<App>,
    headers: HeaderMap,
) -> Result<Json<Value>, ApiError> {
    prizes(&app, Some(admin(&app, &headers)?), true).await
}

#[derive(Deserialize)]
pub struct Page {
    before: Option<i64>,
}

async fn order_page(app: &App, user: Option<u64>, page: Page) -> Result<Json<Value>, ApiError> {
    let mut data = rpc(
        app,
        "/rpc/reward_orders",
        json!({"p_user":user, "p_before":page.before}),
    )
    .await?;
    let orders = data
        .as_array_mut()
        .ok_or(ApiError(StatusCode::BAD_GATEWAY, "兑换记录格式有误。"))?;
    let more = orders.len() > 25;
    orders.truncate(25);
    Ok(Json(json!({"orders":orders, "more":more})))
}

pub async fn orders(
    State(app): State<App>,
    headers: HeaderMap,
    Query(page): Query<Page>,
) -> Result<Json<Value>, ApiError> {
    order_page(&app, Some(member(&app, &headers)?), page).await
}

pub async fn admin_orders(
    State(app): State<App>,
    headers: HeaderMap,
    Query(page): Query<Page>,
) -> Result<Json<Value>, ApiError> {
    admin(&app, &headers)?;
    order_page(&app, None, page).await
}

pub(crate) async fn change(app: &App, path: &str, params: Value) -> Result<Response, ApiError> {
    let data = rpc(app, path, params).await?;
    let status = if data.get("error").is_some() {
        StatusCode::CONFLICT
    } else {
        StatusCode::OK
    };
    Ok((status, Json(data)).into_response())
}

pub async fn score_reviews(
    State(app): State<App>,
    headers: HeaderMap,
) -> Result<Json<Value>, ApiError> {
    admin(&app, &headers)?;
    Ok(Json(rpc(&app, "/rpc/score_reviews", json!({})).await?))
}

#[derive(Deserialize)]
pub struct ScoreReview {
    id: String,
    approve: bool,
}

pub async fn review_score(
    State(app): State<App>,
    headers: HeaderMap,
    Json(review): Json<ScoreReview>,
) -> Result<Response, ApiError> {
    let user = admin(&app, &headers)?;
    if !crate::history::valid_id(&review.id) {
        return Err(ApiError(StatusCode::BAD_REQUEST, "对局编号无效。"));
    }
    change(
        &app,
        "/rpc/review_score",
        json!({"p_id":review.id,"p_admin":user,"p_approve":review.approve}),
    )
    .await
}

#[derive(Deserialize)]
pub struct Prize {
    id: Option<i32>,
    version: Option<i64>,
    name: String,
    category: String,
    description: String,
    cost: i32,
    stock: Option<i32>,
    active: bool,
    #[serde(default)]
    codes: Vec<String>,
}

pub async fn save(
    State(app): State<App>,
    headers: HeaderMap,
    Json(p): Json<Prize>,
) -> Result<Response, ApiError> {
    admin(&app, &headers)?;
    let category = p.category.trim();
    if p.name.trim().chars().count() > 80
        || !(1..=40).contains(&category.chars().count())
        || p.description.chars().count() > 500
        || p.cost < 1
        || p.stock.is_some_and(|stock| stock < 0)
        || p.id.is_some() != p.version.is_some()
    {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "请检查奖品类型、兑换积分和库存。",
        ));
    }
    let codes: Vec<_> = p
        .codes
        .iter()
        .map(|code| code.trim())
        .filter(|code| !code.is_empty())
        .collect();
    if codes.len() > 200
        || codes.iter().any(|code| {
            code.chars().count() > 128
                || code.chars().any(|ch| ch.is_whitespace() || ch.is_control())
        })
    {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "每次最多录入 200 个兑换码。每行一个，每个最多 128 字符。",
        ));
    }
    if !codes.is_empty() && category != "兑换券" {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "只有兑换券类型可以录入兑换码。",
        ));
    }
    let name = if p.name.trim().is_empty() {
        category
    } else {
        p.name.trim()
    };
    change(&app, "/rpc/save_prize_with_codes", json!({"p_id":p.id,"p_version":p.version,"p_name":name,
        "p_category":category,"p_description":p.description.trim(),"p_cost":p.cost,"p_stock":p.stock,
        "p_active":p.active,"p_codes":codes})).await
}

#[derive(Deserialize)]
pub struct Exchange {
    prize: i32,
    cost: i32,
    request: String,
}

pub async fn redeem(
    State(app): State<App>,
    headers: HeaderMap,
    Json(input): Json<Exchange>,
) -> Result<Response, ApiError> {
    let user = member(&app, &headers)?;
    if input.prize <= 0
        || input.cost <= 0
        || input.request.len() != 32
        || !input.request.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(ApiError(StatusCode::BAD_REQUEST, "兑换参数无效。"));
    }
    change(
        &app,
        "/rpc/redeem_prize",
        json!({"p_user":user,"p_prize":input.prize,"p_cost":input.cost,"p_request":input.request}),
    )
    .await
}

#[derive(Deserialize)]
pub struct Order {
    id: i64,
}

pub async fn fulfill(
    State(app): State<App>,
    headers: HeaderMap,
    Json(order): Json<Order>,
) -> Result<Response, ApiError> {
    admin(&app, &headers)?;
    change(&app, "/rpc/fulfill_reward", json!({"p_id":order.id})).await
}
