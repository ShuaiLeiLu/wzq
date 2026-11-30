use std::{collections::HashMap, sync::LazyLock};

use rquickjs::{CatchResultExt, Context, Function, Runtime};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::history::Journal;

const SQUARES: usize = 9 * 10;
const UNAVAILABLE: &str = "象棋裁判暂时不可用，请重试。";
pub(crate) const SOURCE: &str =
    "https://github.com/lengyanyu258/xiangqi.js/tree/f9019ac2303d4b80ef0b82fd0515bfb55a80a62b";
pub(crate) const LICENSE: &str = include_str!("xiangqi/vendor/LICENSE");

#[derive(Clone, Deserialize, Serialize)]
struct Position {
    #[serde(skip_serializing)]
    fen: String,
    board: Vec<Option<char>>,
    turn: u8,
    check: bool,
    #[serde(skip_serializing)]
    draw: bool,
    legal: Vec<[usize; 2]>,
}

thread_local! {
    static ENGINE: rquickjs::Result<Context> = (|| {
        let runtime = Runtime::new()?;
        let context = Context::full(&runtime)?;
        context.with(|ctx| ctx.eval::<(), _>(concat!(
            include_str!("xiangqi/vendor/xiangqi.js"),
            "\n",
            include_str!("xiangqi/adapter.js"),
        )))?;
        Ok(context)
    })();
}

fn position(fen: &str, step: Option<[usize; 2]>) -> Result<Position, &'static str> {
    let [from, to] = step.map_or([None; 2], |step| step.map(|index| Some(index as i32)));
    let output: String = ENGINE.with(|engine| {
        engine.as_ref().map_err(|_| UNAVAILABLE)?.with(|ctx| {
            let f: Function = ctx
                .globals()
                .get("xiangqiPosition")
                .map_err(|_| UNAVAILABLE)?;
            f.call((fen, from, to)).catch(&ctx).map_err(|error| {
                eprintln!("xiangqi.js: {error}");
                UNAVAILABLE
            })
        })
    })?;
    serde_json::from_str::<Option<Position>>(&output)
        .map_err(|_| UNAVAILABLE)?
        .ok_or("这一步不符合象棋规则。")
}

static OPENING: LazyLock<Result<Position, &'static str>> = LazyLock::new(|| position("", None));

pub(crate) fn check_engine() -> Result<(), &'static str> {
    OPENING.as_ref().map(|_| ()).map_err(|&error| error)
}

fn repetition_key(fen: &str) -> &str {
    let end = fen.find(" - - ").expect("valid engine FEN");
    &fen[..end]
}

#[derive(Serialize)]
pub(crate) struct Game {
    #[serde(flatten)]
    position: Position,
    status: &'static str,
    moves: usize,
    last: Option<[usize; 2]>,
    winner: Option<u8>,
    reason: Option<&'static str>,
    #[serde(skip)]
    repeated: HashMap<String, u8>,
    #[serde(skip)]
    journal: Journal,
}

impl Game {
    pub(crate) fn new(journal: Journal) -> Self {
        let position = OPENING
            .as_ref()
            .expect("Xiangqi engine validated at startup")
            .clone();
        Self {
            repeated: HashMap::from([(repetition_key(&position.fen).into(), 1)]),
            position,
            status: "playing",
            moves: 0,
            last: None,
            winner: None,
            reason: None,
            journal,
        }
    }

    pub(crate) fn playing(&self) -> bool {
        self.status == "playing"
    }

    pub(crate) fn finish(&mut self, winner: Option<u8>, reason: &'static str) {
        self.status = "finished";
        self.winner = winner;
        self.reason = Some(reason);
        self.position.legal.clear();
        self.journal.finish(
            match winner {
                Some(1) => "红方获胜",
                Some(2) => "黑方获胜",
                _ => "和棋",
            },
            json!({"winner":winner,"reason":reason}),
        );
    }

    pub(crate) fn action(
        &mut self,
        seat: usize,
        action: &str,
        data: &Value,
    ) -> Result<(), &'static str> {
        if !self.playing() {
            return Err("本局已结束。");
        }
        if action == "xiangqi-resign" {
            self.journal.event(Some(seat), "认输", Value::Null);
            self.finish(Some(2 - seat as u8), "resign");
            return Ok(());
        }
        if self.position.turn != seat as u8 + 1 {
            return Err("现在轮到对方走棋。");
        }
        let square = |field| {
            data[field]
                .as_u64()
                .filter(|&i| i < SQUARES as u64)
                .map(|i| i as usize)
        };
        let (Some(from), Some(to)) = (square("from"), square("to")) else {
            return Err("请选择棋子和目标位置。");
        };
        if !self.position.legal.contains(&[from, to]) {
            return Err("这一步不符合象棋规则。");
        }
        let moving = self.position.board[from];
        let captured = self.position.board[to];
        let next = position(&self.position.fen, Some([from, to]))?;
        self.moves += 1;
        self.last = Some([from, to]);
        self.journal.event(
            Some(seat),
            if captured.is_some() {
                "吃子"
            } else {
                "走棋"
            },
            json!({"from":from,"to":to,"piece":moving,"taken":captured,"check":next.check}),
        );
        self.position = next;
        if self.position.legal.is_empty() {
            self.finish(
                Some(seat as u8 + 1),
                if self.position.check {
                    "checkmate"
                } else {
                    "stalemate"
                },
            );
        } else if self.position.draw {
            self.finish(None, "xiangqi-draw");
        } else {
            let count = self
                .repeated
                .entry(repetition_key(&self.position.fen).into())
                .or_default();
            *count += 1;
            if *count == 3 {
                self.finish(None, "repetition");
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opening_and_repetition_respect_legal_moves_and_turns() {
        let mut game = Game::new(Journal::default());
        assert_eq!(game.position.turn, 1);
        assert_eq!(game.position.board[85], Some('K'));
        assert_eq!(game.position.board[4], Some('k'));
        assert_eq!(game.position.board.iter().flatten().count(), 32);
        let step = |game: &mut Game, seat, from, to| {
            game.action(seat, "xiangqi-move", &json!({"from":from,"to":to}))
        };
        assert!(step(&mut game, 1, 1, 18).is_err());
        assert!(step(&mut game, 0, 82, 75).is_err());
        assert!(step(&mut game, 0, 82, 90).is_err());
        for _ in 0..2 {
            for (seat, from, to) in [(0, 82, 63), (1, 1, 18), (0, 63, 82), (1, 18, 1)] {
                step(&mut game, seat, from, to).unwrap();
            }
        }
        assert_eq!(
            (game.status, game.winner, game.reason),
            ("finished", None, Some("repetition"))
        );
    }

    #[test]
    fn checkmate_and_stalemate_award_the_winner() {
        for (fen, from, to, reason) in [
            ("4k4/R2R5/9/9/9/9/4P4/9/9/4K4 r - - 0 1", 9, 0, "checkmate"),
            (
                "4k4/3R5/5R3/9/9/9/4P4/9/9/4K4 r - - 0 1",
                23,
                14,
                "stalemate",
            ),
        ] {
            let mut game = Game::new(Journal::default());
            game.position = position(fen, None).unwrap();
            game.action(0, "xiangqi-move", &json!({"from":from,"to":to}))
                .unwrap();
            assert_eq!(
                (game.status, game.winner, game.reason),
                ("finished", Some(1), Some(reason))
            );
        }
    }
}
