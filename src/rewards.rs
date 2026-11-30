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

fn admin(app: &App, headers: &HeaderMap) -> Result<u64, ApiError> {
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

async fn rpc(app: &App, path: &str, data: Value) -> Result<Value, ApiError> {
    let unavailable = ApiError(
        StatusCode::SERVICE_UNAVAILABLE,
        "积分服务暂时不可用，请稍后重试。",
    );
    let response = app.leaderboard.rpc(path, data).await.map_err(|err| {
        eprintln!("rewards RPC {path}: {err}");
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

async fn change(app: &App, path: &str, params: Value) -> Result<Response, ApiError> {
    let data = rpc(app, path, params).await?;
    let status = if data.get("error").is_some() {
        StatusCode::CONFLICT
    } else {
        StatusCode::OK
    };
    Ok((status, Json(data)).into_response())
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
}

pub async fn save(
    State(app): State<App>,
    headers: HeaderMap,
    Json(p): Json<Prize>,
) -> Result<Response, ApiError> {
    admin(&app, &headers)?;
    if p.name.trim().chars().count() > 80
        || !(1..=40).contains(&p.category.trim().chars().count())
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
    let name = if p.name.trim().is_empty() {
        p.category.trim()
    } else {
        p.name.trim()
    };
    change(&app, "/rpc/save_prize", json!({"p_id":p.id,"p_version":p.version,"p_name":name,
        "p_category":p.category.trim(),"p_description":p.description.trim(),"p_cost":p.cost,"p_stock":p.stock,"p_active":p.active})).await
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
