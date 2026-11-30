// Translate between GameNest's native room state and the snapshot used by the lobby.
function advance(previous, move, seat) {
  const state = exports.createState();
  const point = index => ({ row: Math.floor(index / SIZE), col: index % SIZE });
  const index = ({ row, col }) => row * SIZE + col;
  if (previous != null) {
    const p = JSON.parse(previous);
    state.board = state.board.map((_, row) => p.board.slice(row * SIZE, (row + 1) * SIZE));
    state.currentPlayer = p.turn - 1;
    state.phase = p.status;
    state.koPoint = p.ko === null ? null : point(p.ko);
    state.captures = p.captures;
    state.consecutivePasses = p.passes;
    state.deadMarks = p.dead.map(point);
    state.accepted = p.confirmed;
    state.resumePlayer = p.resumePlayer;
    const error = exports.handleMove(JSON.parse(move), state, seat);
    if (error) return JSON.stringify({ error });
  }

  let scores = state.finalScores;
  if (state.phase === 'scoring') {
    const preview = state.board.map(row => row.slice());
    for (const { row, col } of state.deadMarks) preview[row][col] = EMPTY;
    scores = scoreGame(preview);
  }
  return JSON.stringify({ position: {
    board: state.board.flat(),
    status: state.winner !== null ? 'finished' : state.phase,
    turn: state.currentPlayer + 1,
    captures: state.captures,
    passes: state.consecutivePasses,
    dead: state.deadMarks.map(index),
    confirmed: state.accepted,
    ko: state.koPoint && index(state.koPoint),
    resumePlayer: state.resumePlayer ?? 0,
    // Upstream subtracts the komi from black. Show the equivalent white bonus.
    score: scores ? [scores.black + 7.5, scores.white + 7.5] : null,
    winner: state.winner === null ? null : state.winner + 1
  } });
}
