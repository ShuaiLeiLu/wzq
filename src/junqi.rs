use rand::{rngs::OsRng, seq::SliceRandom};
use serde::Serialize;
use serde_json::{Value, json};

use crate::history::Journal;

pub const SOURCE: &str = "https://github.com/victorsongyw/land-battle-chess-game/tree/94416edc6178eee379cb98293c581334f90bde93";
pub const LICENSE: &str = include_str!("junqi/LICENSE");
pub const NOTICE: &str = include_str!("junqi/NOTICE");

const ROWS: usize = 12;
const COLS: usize = 5;
const SIZE: usize = ROWS * COLS;
const QUIET_LIMIT: usize = 100;

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
enum Kind {
    Flag,
    Engineer,
    Platoon,
    Company,
    Battalion,
    Regiment,
    Brigade,
    Division,
    General,
    Commander,
    Mine,
    Bomb,
}

#[derive(Clone, Copy)]
struct Piece {
    side: u8,
    kind: Kind,
}

type Board = [Option<Piece>; SIZE];

fn row_col(index: usize) -> (usize, usize) {
    (index / COLS, index % COLS)
}

fn camp(index: usize) -> bool {
    let (row, col) = row_col(index);
    matches!((row.min(ROWS - 1 - row), col), (2 | 4, 1 | 3) | (3, 2))
}

fn headquarters(index: usize) -> bool {
    let (row, col) = row_col(index);
    matches!(row, 0 | 11) && matches!(col, 1 | 3)
}

fn side_at(index: usize) -> u8 {
    if index >= SIZE / 2 { 1 } else { 2 }
}

fn setup_square(index: usize, kind: Kind) -> bool {
    let (row, _) = row_col(index);
    !camp(index)
        && match kind {
            Kind::Flag => headquarters(index),
            Kind::Mine => matches!(row, 0 | 1 | 10 | 11),
            Kind::Bomb => !matches!(row, 5 | 6),
            _ => true,
        }
}

fn direction(from: usize, to: usize) -> (usize, usize) {
    let (r, c) = row_col(from);
    let (s, d) = row_col(to);
    (r.abs_diff(s), c.abs_diff(d))
}

// Ported from the upstream two-player railway graph. The middle crossing
// joins three roads, with through rail on the outer two.
fn rail(from: usize, to: usize) -> bool {
    let (row, col) = row_col(from);
    let (other_row, _) = row_col(to);
    match direction(from, to) {
        (0, 1) => matches!(row, 1 | 5 | 6 | 10),
        (1, 0) => matches!(col, 0 | 4) && (1..=10).contains(&row) && (1..=10).contains(&other_row),
        _ => false,
    }
}

fn road(from: usize, to: usize) -> bool {
    let (row, col) = row_col(from);
    let (other_row, _) = row_col(to);
    if row / 6 != other_row / 6 {
        return direction(from, to) == (1, 0) && matches!(col, 0 | 2 | 4);
    }
    match direction(from, to) {
        (0, 1) | (1, 0) => true,
        (1, 1) => camp(from) || camp(to),
        _ => false,
    }
}

fn legal_targets(board: &Board, from: usize) -> Vec<usize> {
    let Some(piece) = board[from] else {
        return Vec::new();
    };
    if headquarters(from) || matches!(piece.kind, Kind::Mine | Kind::Flag) {
        return Vec::new();
    }
    let available = |to: usize| board[to].is_none_or(|p| p.side != piece.side && !camp(to));
    let (row, col) = row_col(from);
    let mut targets = [false; SIZE];
    for r in row.saturating_sub(1)..=(row + 1).min(ROWS - 1) {
        for c in col.saturating_sub(1)..=(col + 1).min(COLS - 1) {
            let to = r * COLS + c;
            targets[to] = road(from, to) && available(to);
        }
    }
    if piece.kind == Kind::Engineer {
        let mut visited = [false; SIZE];
        visited[from] = true;
        let mut queue = vec![from];
        while let Some(next) = queue.pop() {
            for to in [
                next.checked_sub(COLS),
                Some(next + COLS),
                next.checked_sub(1),
                Some(next + 1),
            ]
            .into_iter()
            .flatten()
            .filter(|&to| to < SIZE)
            {
                if !visited[to] && rail(next, to) {
                    visited[to] = true;
                    targets[to] = available(to);
                    if board[to].is_none() {
                        queue.push(to);
                    }
                }
            }
        }
    } else {
        for step in [1, -1, COLS as isize, -(COLS as isize)] {
            let mut previous = from;
            while let Some(to) = previous
                .checked_add_signed(step)
                .filter(|&to| to < SIZE && rail(previous, to))
            {
                targets[to] = available(to);
                if board[to].is_some() {
                    break;
                }
                previous = to;
            }
        }
    }
    targets
        .iter()
        .enumerate()
        .filter_map(|(to, &yes)| yes.then_some(to))
        .collect()
}

fn legal_moves(board: &Board, side: u8) -> Vec<[usize; 2]> {
    board
        .iter()
        .enumerate()
        .filter(|(_, piece)| piece.is_some_and(|p| p.side == side))
        .flat_map(|(from, _)| {
            legal_targets(board, from)
                .into_iter()
                .map(move |to| [from, to])
        })
        .collect()
}

// Adapted from the MIT-licensed upstream contact rules.
fn fight(attacker: Piece, defender: Piece) -> Option<Piece> {
    use Kind::*;
    match (attacker.kind, defender.kind) {
        (_, Flag) => Some(attacker),
        (Bomb, _) | (_, Bomb) => None,
        (Engineer, Mine) => Some(attacker),
        (_, Mine) => Some(defender),
        (a, b) => match (a as u8).cmp(&(b as u8)) {
            std::cmp::Ordering::Greater => Some(attacker),
            std::cmp::Ordering::Less => Some(defender),
            std::cmp::Ordering::Equal => None,
        },
    }
}

fn arrange(board: &mut Board, side: u8) {
    use Kind::*;
    let mut squares: Vec<_> = (0..SIZE)
        .filter(|&i| side_at(i) == side && !camp(i))
        .collect();
    squares.shuffle(&mut OsRng);
    let special = [Flag, Mine, Mine, Mine, Bomb, Bomb];
    let mut ranks = [
        Commander, General, Division, Division, Brigade, Brigade, Regiment, Regiment, Battalion,
        Battalion, Company, Company, Company, Platoon, Platoon, Platoon, Engineer, Engineer,
        Engineer,
    ];
    ranks.shuffle(&mut OsRng);
    for kind in special.into_iter().chain(ranks) {
        let index = squares
            .iter()
            .position(|&i| setup_square(i, kind))
            .expect("valid formation");
        board[squares.swap_remove(index)] = Some(Piece { side, kind });
    }
}

pub(crate) struct Game {
    board: Board,
    ready: [bool; 2],
    turn: u8,
    moves: usize,
    quiet: usize,
    last: Option<[usize; 2]>,
    revealed_flags: [bool; 2],
    winner: Option<u8>,
    reason: Option<&'static str>,
    journal: Journal,
}

impl Game {
    pub fn new(journal: Journal) -> Self {
        let mut board = [None; SIZE];
        for side in [1, 2] {
            arrange(&mut board, side);
        }
        Self {
            board,
            ready: [false; 2],
            turn: 1,
            moves: 0,
            quiet: 0,
            last: None,
            revealed_flags: [false; 2],
            winner: None,
            reason: None,
            journal,
        }
    }

    pub fn playing(&self) -> bool {
        self.reason.is_none()
    }

    pub fn view(&self, seat: Option<usize>) -> Value {
        let finished = !self.playing();
        let setup = !self.ready.iter().all(|ready| *ready);
        let board: Vec<_> = self.board.iter().map(|piece| {
            piece.map(|piece| {
                let own = seat == Some(usize::from(piece.side - 1));
                let reveal = piece.kind == Kind::Flag && self.revealed_flags[usize::from(piece.side - 1)];
                json!({"side":piece.side,"kind":(own || reveal || (finished && !setup)).then_some(piece.kind)})
            })
        }).collect();
        json!({
            "status": if finished { "finished" } else if setup { "setup" } else { "playing" },
            "board": board, "ready": self.ready, "turn": self.turn, "moves": self.moves,
            "last": self.last, "winner": self.winner, "reason": self.reason,
            "legal": if !finished && !setup && seat == Some(usize::from(self.turn-1)) {
                legal_moves(&self.board, self.turn)
            } else { Vec::new() }
        })
    }

    pub fn finish(&mut self, winner: Option<u8>, reason: &'static str) {
        self.winner = winner;
        self.reason = Some(reason);
        if !self.ready.iter().all(|ready| *ready) {
            self.journal.ranked_players.clear();
        }
        let label = match winner {
            Some(1) => "红方获胜",
            Some(2) => "蓝方获胜",
            _ => "和棋",
        };
        self.journal
            .finish(label, json!({"winner":winner,"reason":reason}));
    }

    pub fn action(&mut self, seat: usize, action: &str, data: &Value) -> Result<(), &'static str> {
        if !self.playing() {
            return Err("本局已结束。");
        }
        let side = seat as u8 + 1;
        if action == "junqi-resign" {
            self.finish(Some(3 - side), "resign");
            return Ok(());
        }
        let cell = |key: &str| {
            data[key]
                .as_u64()
                .filter(|&i| i < SIZE as u64)
                .map(|i| i as usize)
                .ok_or("请选择棋盘上的位置。")
        };
        match action {
            "junqi-shuffle" | "junqi-confirm" | "junqi-swap" => {
                if self.ready[seat] {
                    return Err("阵型已确认。");
                }
                match action {
                    "junqi-shuffle" => arrange(&mut self.board, side),
                    "junqi-confirm" => {
                        self.ready[seat] = true;
                        self.journal.event(Some(seat), "确认布阵", Value::Null);
                    }
                    _ => {
                        let (from, to) = (cell("from")?, cell("to")?);
                        let (Some(a), Some(b)) = (self.board[from], self.board[to]) else {
                            return Err("选择己方两枚棋子交换。");
                        };
                        if a.side != side
                            || b.side != side
                            || !setup_square(from, b.kind)
                            || !setup_square(to, a.kind)
                        {
                            return Err("军旗只能放大本营，地雷须在后两排，炸弹不能放第一排。");
                        }
                        self.board.swap(from, to);
                    }
                }
                Ok(())
            }
            "junqi-move" => {
                if !self.ready.iter().all(|ready| *ready) {
                    return Err("请等待双方确认布阵。");
                }
                if self.turn != side {
                    return Err("现在轮到对方走棋。");
                }
                self.play(side, cell("from")?, cell("to")?)
            }
            _ => Err("军棋暂不支持此操作。"),
        }
    }

    fn play(&mut self, side: u8, from: usize, to: usize) -> Result<(), &'static str> {
        let attacker = self.board[from]
            .filter(|p| p.side == side)
            .ok_or("请先选己方棋子。")?;
        if !legal_targets(&self.board, from).contains(&to) {
            return Err("棋子不能走到这里。");
        }
        let defender = self.board[to];
        let survivor = defender.map_or(Some(attacker), |defender| fight(attacker, defender));
        self.board[from] = None;
        self.board[to] = survivor;
        self.last = Some([from, to]);
        self.moves += 1;
        self.quiet = if defender.is_none() {
            self.quiet + 1
        } else {
            0
        };
        self.turn = 3 - side;
        if let Some(defender) = defender {
            if attacker.kind == Kind::Commander && survivor.is_none_or(|p| p.side != side) {
                self.revealed_flags[usize::from(side - 1)] = true;
            }
            if defender.kind == Kind::Commander && survivor.is_none_or(|p| p.side == side) {
                self.revealed_flags[usize::from(self.turn - 1)] = true;
            }
        }
        let action = match (defender, survivor) {
            (None, _) => "走棋",
            (_, Some(p)) if p.side == side => "进攻方取胜",
            (_, Some(_)) => "防守方取胜",
            _ => "双方同归于尽",
        };
        self.journal.event(
            Some(usize::from(side - 1)),
            action,
            json!({"from":from,"to":to}),
        );
        if defender.is_some_and(|p| p.kind == Kind::Flag) {
            self.finish(Some(side), "flag");
        } else if legal_moves(&self.board, self.turn).is_empty() {
            self.finish(Some(side), "blocked");
        } else if self.quiet >= QUIET_LIMIT {
            self.finish(None, "junqi-draw");
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formations_are_valid_and_hidden() {
        let mut game = Game::new(Journal::default());
        for side in [1, 2] {
            assert_eq!(
                game.board
                    .iter()
                    .flatten()
                    .filter(|p| p.side == side)
                    .count(),
                25
            );
            assert!(
                game.board
                    .iter()
                    .enumerate()
                    .all(|(i, p)| p.is_none_or(|p| setup_square(i, p.kind)))
            );
        }
        assert!(
            game.view(None)["board"]
                .as_array()
                .unwrap()
                .iter()
                .all(|p| p["kind"].is_null())
        );
        assert_eq!(
            game.view(Some(0))["board"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|p| p["kind"].is_string())
                .count(),
            25
        );
        game.action(0, "junqi-confirm", &Value::Null).unwrap();
        assert!(game.action(0, "junqi-shuffle", &Value::Null).is_err());
        game.action(1, "junqi-confirm", &Value::Null).unwrap();
        assert_eq!(game.view(None)["legal"], json!([]));
        assert!(!game.view(Some(0))["legal"].as_array().unwrap().is_empty());
    }

    #[test]
    fn upstream_combat_and_railway_rules() {
        let mut board = [None; SIZE];
        let engineer = Piece {
            side: 1,
            kind: Kind::Engineer,
        };
        let commander = Piece {
            side: 1,
            kind: Kind::Commander,
        };
        let mine = Piece {
            side: 2,
            kind: Kind::Mine,
        };
        let bomb = Piece {
            side: 2,
            kind: Kind::Bomb,
        };
        board[5] = Some(engineer);
        assert!(legal_targets(&board, 5).contains(&8));
        assert!(legal_targets(&board, 5).contains(&29));
        board[5] = Some(commander);
        assert!(!legal_targets(&board, 5).contains(&29));
        board[10] = Some(mine);
        assert!(legal_targets(&board, 5).contains(&10));
        assert!(!legal_targets(&board, 5).contains(&15));
        assert_eq!(fight(engineer, mine).unwrap().side, 1);
        assert_eq!(fight(commander, mine).unwrap().side, 2);
        assert!(fight(commander, bomb).is_none());
        assert!(road(27, 32));
        assert!(!road(26, 31));
    }

    #[test]
    fn taking_the_flag_finishes_for_the_attacking_side() {
        let mut game = Game::new(Journal::default());
        game.board = [None; SIZE];
        game.board[1] = Some(Piece {
            side: 2,
            kind: Kind::Flag,
        });
        game.board[6] = Some(Piece {
            side: 1,
            kind: Kind::Engineer,
        });
        game.board[28] = Some(Piece {
            side: 2,
            kind: Kind::Commander,
        });
        game.ready = [true; 2];
        game.action(0, "junqi-move", &json!({"from":6,"to":1}))
            .unwrap();
        assert_eq!(game.view(None)["winner"], 1);
        assert_eq!(game.view(None)["reason"], "flag");
    }
}
