export const XIANGQI_FACTS = '中国象棋 · 红方先行 · 双人对弈';
export const XIANGQI_RULES = `<p>双方准备后开局，红方先行。选中自己的棋子，再选高亮位置走棋。</p><ul>
  <li>车走直线，马走日字且不能蹩马腿，炮隔一子才能吃子。象走田字且不能过河，士斜走一格，将帅在九宫内走直线一格，双方将帅不能直接照面。兵卒每次前进一步，过河后也可横走。</li>
  <li>将死和困毙都判负，可以中途认输。断线保留座位 45 秒，超时离开判负。</li>
  <li>休闲对局中，相同局面由同一方走棋第三次出现时判和。连续 60 回合未吃子或无进攻子力时也可判和。</li>
  <li>开局时已登录的棋手胜局按当前规则获得积分，输局和和棋记 0 分，胜负场次照常统计。</li>
  </ul><p><a href="/licenses/xiangqi" target="_blank" rel="noopener">xiangqi.js 开源许可</a></p>`;

export const XIANGQI_REASONS = {
  checkmate: '将死', stalemate: '困毙', 'xiangqi-draw': '无进攻子力或 60 回合未吃子',
  repetition: '三次重复局面', resign: '认输', left: '棋手离场'
};
export const XIANGQI_PIECES = { R: '車', N: '馬', B: '相', A: '仕', K: '帥', C: '炮', P: '兵',
  r: '車', n: '馬', b: '象', a: '士', k: '將', c: '砲', p: '卒' };

export const xiangqiCoordinate = index => 'ABCDEFGHI'[index % 9] + (9 - Math.floor(index / 9));
export const xiangqiColor = color => color === 1 ? '红方' : '黑方';
const isRed = piece => piece === piece.toUpperCase();

const grid = '<i class="xiangqi-half"></i><span class="xiangqi-river"><b>楚河</b><b>漢界</b></span><i class="xiangqi-half"></i>';
export function xiangqiGrid() { return grid; }

export function xiangqiArt() {
  const pieces = [[4,'k'], [10,'r'], [25,'c'], [33,'p'], [48,'P'], [64,'C'], [75,'N'], [85,'K']];
  return `<div class="wood xiangqi-art"><div class="wood-lines">${grid}</div>${pieces.map(([i,piece]) =>
    `<i class="xiangqi-piece${isRed(piece) ? ' red' : ''}" style="left:${((i % 9 + 0.5) * 100 / 9).toFixed(3)}%;top:${(Math.floor(i / 9) + 0.5) * 10}%">${XIANGQI_PIECES[piece]}</i>`
  ).join('')}</div>`;
}

export function xiangqiMessage(room) {
  const { game, seats, seat } = room;
  if (!game) return null;
  if (game.status === 'finished') {
    return ['trophy', game.winner ? `${xiangqiColor(game.winner)}获胜` : '和棋', XIANGQI_REASONS[game.reason]];
  }
  if (!seats.every(person => person?.online)) {
    return ['clock', '棋手正在重连', '棋室保留座位 45 秒，双方恢复连接后继续。'];
  }
  const title = seat === -1 ? `${xiangqiColor(game.turn)}走棋` : seat + 1 === game.turn ? '轮到你走棋' : '等待对方走棋';
  const help = seat === -1 ? '棋盘会实时更新。' : '选中自己的棋子，再选择一个高亮位置。';
  return ['grid', game.check ? `${title} · 将军` : title, help];
}

export function createXiangqiBoard(points, run) {
  let selected = null;
  let positionKey;
  function paint(room, myTurn) {
    const game = room.game;
    const key = `${room.id}:${game?.status}:${game?.moves}:${room.seat}`;
    if (key !== positionKey || !myTurn) selected = null;
    positionKey = key;
    const targets = new Set();
    const sources = new Set();
    if (myTurn) for (const [from, to] of game.legal) {
      sources.add(from);
      if (from === selected) targets.add(to);
    }
    for (const [index, point] of points.entries()) {
      const piece = game?.board[index];
      const red = piece && isRed(piece);
      const label = piece ? `${xiangqiColor(red ? 1 : 2)}${XIANGQI_PIECES[piece]}` : '空位';
      point.firstElementChild.textContent = piece ? XIANGQI_PIECES[piece] : '';
      point.firstElementChild.classList.toggle('red', Boolean(red));
      point.classList.toggle('occupied', Boolean(piece));
      point.classList.toggle('selected', selected === index);
      point.classList.toggle('target', targets.has(index));
      point.classList.toggle('recent', game?.last?.includes(index) ?? false);
      point.classList.toggle('checked', Boolean(game?.check && piece === (game.turn === 1 ? 'K' : 'k')));
      point.setAttribute('aria-label', `${point.dataset.coordinate}，${label}${targets.has(index) ? '，可走' : ''}`);
      point.setAttribute('aria-disabled', String(!sources.has(index) && !targets.has(index)));
      point.setAttribute('aria-pressed', String(selected === index));
    }
  }
  function activate(room, index) {
    if (room.game.legal.some(([from, to]) => from === selected && to === index)) {
      run('xiangqi-move', { from: selected, to: index });
    } else {
      selected = selected === index ? null : index;
      paint(room, true);
    }
  }
  return { paint, activate };
}
