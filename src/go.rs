use std::{collections::HashSet, sync::LazyLock};

use rquickjs::{CatchResultExt, Context, Function, Runtime};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::history::Journal;

pub const SIZE: usize = 19;

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Position {
    status: String,
    board: Vec<u8>,
    turn: u8,
    captures: [usize; 2],
    passes: u8,
    dead: Vec<usize>,
    confirmed: [bool; 2],
    ko: Option<usize>,
    resume_player: usize,
    score: Option<[f32; 2]>,
    winner: Option<u8>,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Reply {
    Success { position: Position },
    Invalid { error: String },
}

fn load_module() -> rquickjs::Result<Context> {
    let runtime = Runtime::new()?;
    let context = Context::full(&runtime)?;
    context.with(|ctx| {
        ctx.eval::<(), _>(concat!(
            "const exports = {};\n",
            include_str!("go/gamenest/go.js"),
            "\n",
            include_str!("go/adapter.js")
        ))
    })?;
    Ok(context)
}

// A worker caches only the trusted module. Each invocation gets its own match state.
thread_local! {
    static MODULE: rquickjs::Result<Context> = load_module();
}

fn advance(
    previous: Option<&Position>,
    action: Value,
    seat: usize,
) -> Result<Position, &'static str> {
    const UNAVAILABLE: &str = "围棋裁判暂时不可用，请重试。";
    let previous = previous.map(|p| serde_json::to_string(p).expect("serializable position"));
    let output: String = MODULE.with(|module| {
        let ctx = module.as_ref().map_err(|_| UNAVAILABLE)?;
        ctx.with(|js| {
            let f: Function = js.globals().get("advance").map_err(|_| UNAVAILABLE)?;
            f.call((previous, action.to_string(), seat as i32))
                .catch(&js)
                .map_err(|error| {
                    eprintln!("GameNest move failed: {error}");
                    UNAVAILABLE
                })
        })
    })?;
    match serde_json::from_str(&output).map_err(|_| UNAVAILABLE)? {
        Reply::Success { position } => Ok(position),
        Reply::Invalid { error } => Err(match error.as_str() {
            "go_position_occupied" => "请选择棋盘上的空交叉点。",
            "go_suicide_point" => "此处落子后无气，不能自杀。",
            "go_ko_rule" => "不能立即回提，请另选落点。",
            "g_not_your_turn" => "现在轮到对方落子。",
            "go_mark_empty" => "请选择需要标记的棋子。",
            _ => "当前无法执行此操作。",
        }),
    }
}

static OPENING: LazyLock<Result<Position, &'static str>> =
    LazyLock::new(|| advance(None, Value::Null, 0));

pub fn check_engine() -> Result<(), &'static str> {
    OPENING.as_ref().map(|_| ()).map_err(|&e| e)
}

#[derive(Serialize)]
pub struct Game {
    #[serde(flatten)]
    position: Position,
    moves: usize,
    last: Option<usize>,
    revision: u64,
    reason: Option<&'static str>,
    #[serde(skip)]
    positions: HashSet<Vec<u8>>,
    #[serde(skip)]
    journal: Journal,
}

impl Game {
    pub fn new(journal: Journal) -> Self {
        let position = OPENING
            .as_ref()
            .expect("GameNest validated at startup")
            .clone();
        Self {
            positions: HashSet::from([position.board.clone()]),
            position,
            moves: 0,
            last: None,
            revision: 0,
            reason: None,
            journal,
        }
    }

    pub fn playing(&self) -> bool {
        self.reason.is_none()
    }

    pub fn finish(&mut self, winner: u8, reason: &'static str) {
        let p = &mut self.position;
        if reason != "score" {
            p.score = None;
            p.dead.clear();
        }
        p.status = "finished".into();
        p.winner = Some(winner);
        self.reason = Some(reason);
        self.journal.finish(
            if winner == 1 {
                "黑棋获胜"
            } else {
                "白棋获胜"
            },
            json!({"winner":winner, "reason":reason, "score":p.score,"placements":self.positions.len()-1}),
        );
    }

    pub fn action(&mut self, seat: usize, action: &str, data: &Value) -> Result<(), &'static str> {
        if !self.playing() {
            return Err("本局已结束。");
        }
        if action == "go-resign" {
            self.journal.event(Some(seat), "认输", Value::Null);
            self.finish(2 - seat as u8, "resign");
            return Ok(());
        }
        let scoring = matches!(action, "go-mark" | "go-confirm" | "go-resume");
        if scoring
            && (self.position.status != "scoring"
                || data["revision"].as_u64() != Some(self.revision))
        {
            return Err("数子状态已更新，请核对棋盘。");
        }

        if action == "go-confirm" && self.position.confirmed[seat] {
            return Ok(());
        }

        let index = data["index"]
            .as_u64()
            .and_then(|n| usize::try_from(n).ok())
            .filter(|&i| i < SIZE * SIZE);
        let mut detail = Value::Null;
        let (command, description) = match action {
            "go-move" | "go-mark" => {
                let i = index.ok_or("请选择棋盘上的交叉点。")?;
                detail = json!({"index":i});
                let mut cmd = json!({"row":i / SIZE, "col":i % SIZE});
                let description = if action == "go-mark" {
                    cmd["type"] = json!("mark");
                    if self.position.dead.contains(&i) {
                        "取消死子标记"
                    } else {
                        "标记死子"
                    }
                } else {
                    "落子"
                };
                (cmd, description)
            }
            "go-pass" => (json!({"pass":true}), "停一手"),
            "go-confirm" => (json!({"type":"accept"}), "确认数子"),
            "go-resume" => (json!({"type":"resume"}), "继续对弈"),
            _ => return Err("当前无法执行此操作。"),
        };

        let next = advance(Some(&self.position), command, seat)?;
        if action == "go-move" {
            if !self.positions.insert(next.board.clone()) {
                return Err("这一步会重复之前的盘面，请另选落点。");
            }
            let removed: Vec<_> = self
                .position
                .board
                .iter()
                .zip(&next.board)
                .enumerate()
                .filter_map(|(i, (&before, &after))| (before != 0 && after == 0).then_some(i))
                .collect();
            detail["captured"] = json!(removed);
        }
        if matches!(action, "go-pass" | "go-move") {
            self.moves += 1;
            self.last = if action == "go-pass" { None } else { index };
        }
        if next.status == "scoring" && (self.position.status != "scoring" || action == "go-mark") {
            self.revision += 1;
        }
        self.position = next;
        self.journal.event(Some(seat), description, detail);
        if let Some(winner) = self.position.winner {
            self.finish(winner, "score");
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn position(black: &[usize], white: &[usize]) -> Game {
        let mut game = Game::new(Journal::default());
        for (color, stones) in [(1, black), (2, white)] {
            for &i in stones {
                game.position.board[i] = color;
            }
        }
        game.positions.insert(game.position.board.clone());
        game
    }

    #[test]
    fn captures_entire_edge_chain_and_rejects_suicide_without_changing_turn() {
        let mut game = position(&[2, SIZE + 1], &[0, 1]);
        game.action(0, "go-move", &json!({"index":SIZE})).unwrap();
        assert_eq!(
            (
                game.position.board[0],
                game.position.board[1],
                game.position.captures
            ),
            (0, 0, [2, 0])
        );
        let mut suicide = position(&[], &[1, SIZE]);
        let before = suicide.position.board.clone();
        assert!(suicide.action(0, "go-move", &json!({"index":0})).is_err());
        assert_eq!(
            (suicide.position.board, suicide.position.turn, suicide.moves),
            (before, 1, 0)
        );
    }

    #[test]
    fn cannot_recapture_a_ko_until_the_board_changes() {
        let mut game = position(
            &[1, SIZE, 2 * SIZE + 1],
            &[2, SIZE + 1, SIZE + 3, 2 * SIZE + 2],
        );
        // The white stone at B18 has just one liberty at C18.
        game.action(0, "go-move", &json!({"index":SIZE + 2}))
            .unwrap();
        assert_eq!(game.position.board[SIZE + 1], 0);
        assert!(
            game.action(1, "go-move", &json!({"index":SIZE + 1}))
                .is_err()
        );
        game.action(1, "go-move", &json!({"index":100})).unwrap();
        game.action(0, "go-move", &json!({"index":200})).unwrap();
        game.action(1, "go-move", &json!({"index":SIZE + 1}))
            .unwrap();
        assert_eq!(game.position.board[SIZE + 2], 0);
    }

    #[test]
    fn scoring_requires_agreement_on_the_same_dead_groups_and_can_resume() {
        let mut game = position(&[1, SIZE], &[0, (SIZE * SIZE) - 1]);
        for seat in [0, 1] {
            game.action(seat, "go-pass", &Value::Null).unwrap();
        }
        assert_eq!(game.position.score, Some([2.0, 9.5]));
        game.action(0, "go-confirm", &json!({"revision":1}))
            .unwrap();
        game.action(1, "go-mark", &json!({"revision":1,"index":0}))
            .unwrap();
        assert_eq!(game.position.score, Some([3.0, 8.5]));
        assert_eq!(game.position.confirmed, [false; 2]);
        assert!(
            game.action(0, "go-confirm", &json!({"revision":1}))
                .is_err()
        );
        game.action(0, "go-resume", &json!({"revision":2})).unwrap();
        assert!(game.position.dead.is_empty() && game.position.score.is_none());
        assert_eq!(
            (
                game.position.turn,
                game.position.passes,
                game.position.board[0]
            ),
            (1, 0, 2)
        );
        for seat in [0, 1] {
            game.action(seat, "go-pass", &Value::Null).unwrap();
        }
        game.action(1, "go-mark", &json!({"revision":3,"index":0}))
            .unwrap();
        for seat in [0, 1] {
            game.action(seat, "go-confirm", &json!({"revision":4}))
                .unwrap();
        }
        assert_eq!(
            (
                game.position.status.as_str(),
                game.position.winner,
                game.reason
            ),
            ("finished", Some(2), Some("score"))
        );
        assert_eq!(game.position.score, Some([3.0, 8.5]));
        assert_eq!(game.position.board[0], 0);
        assert!(game.action(0, "go-pass", &Value::Null).is_err());
    }
}
