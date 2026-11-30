const files = "abcdefghi";

function square(index) {
  return files[index % 9] + (9 - Math.floor(index / 9));
}

function index(square) {
  return (9 - Number(square[1])) * 9 + files.indexOf(square[0]);
}

function xiangqiPosition(fen, from, to) {
  const game = new Xiangqi();
  if (fen && !game.load(fen)) throw new Error("Invalid stored Xiangqi position");
  if (from != null && !game.move({ from: square(from), to: square(to) })) return "null";

  return JSON.stringify({
    fen: game.fen(),
    board: game.board().flat().map(piece => piece ? (piece.color === game.RED ?
      piece.type.toUpperCase() : piece.type) : null),
    turn: game.turn() === game.RED ? 1 : 2,
    check: game.in_check(),
    draw: game.in_draw(),
    legal: game.moves({ verbose: true }).map(move => [index(move.from), index(move.to)])
  });
}
