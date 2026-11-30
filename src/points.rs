use axum::{
    Json,
    extract::{Path, Query, State},
    http::{HeaderMap, StatusCode},
    response::Response,
};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    App,
    auth::ApiError,
    rewards::{admin, change, rpc},
};

pub async fn rules(State(app): State<App>) -> Result<Json<Value>, ApiError> {
    rpc(&app, "/rpc/game_point_rules", json!({}))
        .await
        .map(Json)
}

#[derive(Deserialize)]
pub struct Rule {
    game: String,
    points: i32,
}

pub async fn save_rule(
    State(app): State<App>,
    headers: HeaderMap,
    Json(rule): Json<Rule>,
) -> Result<Response, ApiError> {
    admin(&app, &headers)?;
    change(
        &app,
        "/rpc/save_game_point_rule",
        json!({"p_game":rule.game,"p_points":rule.points}),
    )
    .await
}

#[derive(Deserialize)]
pub struct UsersQuery {
    search: Option<String>,
    after: Option<i64>,
}

pub async fn users(
    State(app): State<App>,
    headers: HeaderMap,
    Query(query): Query<UsersQuery>,
) -> Result<Json<Value>, ApiError> {
    admin(&app, &headers)?;
    let search = query.search.as_deref().unwrap_or_default().trim();
    if search.chars().count() > 64 || search.contains('\0') {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "请输入有效的用户 ID 或昵称。",
        ));
    }
    let mut data = rpc(
        &app,
        "/rpc/point_users",
        json!({"p_search":search,"p_after":query.after}),
    )
    .await?;
    let users = data
        .as_array_mut()
        .ok_or(ApiError(StatusCode::BAD_GATEWAY, "用户积分数据格式有误。"))?;
    let more = users.len() > 25;
    users.truncate(25);
    Ok(Json(json!({"users":users,"more":more})))
}

pub async fn adjustments(
    State(app): State<App>,
    headers: HeaderMap,
    Path(id): Path<i64>,
) -> Result<Json<Value>, ApiError> {
    admin(&app, &headers)?;
    rpc(&app, "/rpc/point_adjustments", json!({"p_user":id}))
        .await
        .map(Json)
}

#[derive(Deserialize)]
pub struct Adjustment {
    request: String,
    delta: i32,
    reason: String,
}

pub async fn adjust(
    State(app): State<App>,
    headers: HeaderMap,
    Path(id): Path<i64>,
    Json(adjustment): Json<Adjustment>,
) -> Result<Response, ApiError> {
    let admin_id = admin(&app, &headers)?;
    let reason = adjustment.reason.trim();
    if adjustment.delta == 0
        || reason.is_empty()
        || reason.chars().count() > 200
        || reason.contains('\0')
        || adjustment.request.len() != 32
        || !adjustment
            .request
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit())
    {
        return Err(ApiError(
            StatusCode::BAD_REQUEST,
            "请输入有效的积分调整和原因。",
        ));
    }
    change(
        &app,
        "/rpc/adjust_points",
        json!({"p_user":id,"p_admin":admin_id,"p_request":adjustment.request,
            "p_delta":adjustment.delta,"p_reason":reason}),
    )
    .await
}
