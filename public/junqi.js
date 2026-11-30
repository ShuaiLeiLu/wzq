export const JUNQI_FACTS = '双人暗棋 · 红方先行 · 夺旗获胜';
export const JUNQI_REASONS = { flag: '夺取军旗', blocked: '对方无棋可走', 'junqi-draw': '连续 100 手未吃子', resign: '认输', left: '棋手离场' };
export const JUNQI_RULES = '<p>双人暗棋，12 行 × 5 列，双方各 25 枚棋子。对方和观众只能看到未揭示棋子的阵营。</p><ul><li>双方准备后进入布阵。可以随机布阵，也可以选择己方两枚棋子交换位置。军旗须在大本营，地雷须在后两排，炸弹不能放在前沿。双方确认后由红方先行。</li><li>普通道路每次走一格，行营有斜线相连。铁路上可以沿直线走多格，工兵还能沿铁路转弯，棋子会阻挡线路。行营内的棋子受保护，大本营里的棋子不能离开。</li><li>军阶从司令到工兵由大到小，同级相遇一起出局。工兵可排地雷，炸弹交战时通常同归于尽。司令阵亡后公开己方军旗，夺旗或让对方无棋可走即获胜。连续 100 手未吃子判和。</li><li>登录棋手正式开局后胜局按当前规则获得积分，负局和和棋记 0 分。掉线保留座位 45 秒。</li></ul><p><a href="/licenses/junqi" target="_blank" rel="noopener">陆战棋规则来源与 MIT 许可证</a></p>';

const COLS = 5;
const ROWS = 12;
const PIECES = {
  flag: '军旗', engineer: '工兵', platoon: '排长', company: '连长', battalion: '营长', regiment: '团长',
  brigade: '旅长', division: '师长', general: '军长', commander: '司令', mine: '地雷', bomb: '炸弹'
};

export const junqiColor = side => side === 1 ? '红方' : '蓝方';
export const junqiCoordinate = index => `${'ABCDE'[index % COLS]}${Math.floor(index / COLS) + 1}`;

function terrain(row, col) {
  const backRow = Math.min(row, ROWS - 1 - row);
  if (backRow === 0 && (col === 1 || col === 3)) return 'hq';
  if ((backRow === 2 || backRow === 4) && (col === 1 || col === 3) || backRow === 3 && col === 2) return 'camp';
  return 'post';
}

export function junqiArt() {
  return '<div class="junqi-art"><span>司令</span><span>工兵</span><span>军旗</span></div>';
}

export function drawJunqiGrid(parent) {
  const canvas = document.createElement('canvas');
  canvas.width = 500;
  canvas.height = 720;
  parent.replaceChildren(canvas);
  const ctx = canvas.getContext('2d');
  const x = col => (col + .5) * canvas.width / COLS;
  const y = row => (row + .5) * canvas.height / ROWS;
  function line(r, c, s, d, rail = false) {
    ctx.strokeStyle = rail ? '#52462f' : '#8b724d';
    ctx.lineWidth = rail ? 6 : 2;
    ctx.beginPath();
    ctx.moveTo(x(c), y(r));
    ctx.lineTo(x(d), y(s));
    ctx.stroke();
  }
  for (let row = 0; row < ROWS; row++) {
    for (let col = 0; col < COLS; col++) {
      if (col + 1 < COLS) line(row, col, row, col + 1, [1, 5, 6, 10].includes(row));
      if (row + 1 === ROWS) continue;
      if (row !== 5 || col % 2 === 0) line(row, col, row + 1, col, col % 4 === 0 && row >= 1 && row < 10);
      if (row !== 5) {
        for (const next of [col - 1, col + 1]) {
          if (next < 0 || next >= COLS) continue;
          if (terrain(row, col) === 'camp' || terrain(row + 1, next) === 'camp') line(row, col, row + 1, next);
        }
      }
    }
  }
}

export function junqiMessage(room) {
  const { game, seats, seat } = room;
  if (!game) return null;
  if (game.status === 'finished') return ['trophy', game.winner ? `${junqiColor(game.winner)}获胜` : '和棋', JUNQI_REASONS[game.reason] ?? '对局结束'];
  if (game.status === 'setup') {
    if (seat === -1) return ['eye', '双方布阵中', '双方确认阵型后开始走棋。'];
    return game.ready[seat]
      ? ['check', '阵型已确认', '等待对方确认布阵。']
      : ['grid', '布置你的阵型', '选中己方两枚棋子交换，或随机布阵。'];
  }
  if (!seats.every(person => person?.online)) return ['clock', '棋手正在重连', '双方恢复连接后继续走棋。'];
  if (seat === -1) return ['eye', '正在观战', `${junqiColor(game.turn)}走棋。`];
  return game.turn === seat + 1
    ? ['grid', '轮到你走棋', '选中己方棋子，再选择可走的位置。']
    : ['clock', '等待对方走棋', `${junqiColor(game.turn)}回合。`];
}

export function createJunqiBoard(points, run) {
  let selected = null;
  let lastView = '';

  function targets(game) {
    return new Set((game?.legal ?? []).filter(([from]) => from === selected).map(([, to]) => to));
  }

  function paint(room, canAct) {
    const { game, seat } = room;
    const view = `${room.id}:${seat}:${game?.status}:${game?.moves}:${game?.ready?.[seat]}`;
    if (view !== lastView || !canAct) selected = null;
    lastView = view;
    const setup = game?.status === 'setup' && seat >= 0 && !game.ready[seat];
    const playing = game?.status === 'playing' && game.turn === seat + 1;
    const sources = new Set((game?.legal ?? []).map(([from]) => from));
    const destinations = targets(game);
    points.forEach((point, index) => {
      const piece = game?.board[index];
      const land = terrain(Math.floor(index / COLS), index % COLS);
      const label = land === 'camp' ? '行营' : land === 'hq' ? '大本营' : '兵站';
      point.dataset.terrain = land;
      point.dataset.side = piece?.side ?? '';
      point.dataset.covered = piece && !piece.kind ? 'true' : 'false';
      point.classList.toggle('junqi-selected', selected === index);
      point.classList.toggle('junqi-target', destinations.has(index));
      point.classList.toggle('junqi-last', Boolean(game?.last?.includes(index)));
      const glyph = piece ? PIECES[piece.kind] ?? '◆' : ({camp:'营', hq:'营部', post:''})[land];
      if (point.firstElementChild.textContent !== glyph) point.firstElementChild.textContent = glyph;
      point.setAttribute('aria-label', `${point.dataset.coordinate}，${label}，${piece ? junqiColor(piece.side) + (PIECES[piece.kind] ?? '暗子') : '空位'}`);
      const enabled = canAct && (setup ? piece?.side === seat + 1 : playing && (sources.has(index) || destinations.has(index)));
      point.setAttribute('aria-disabled', String(!enabled));
    });
  }

  function activate(room, index) {
    const { game, seat } = room;
    const setup = game.status === 'setup';
    if (selected === index) {
      selected = null;
    } else if (selected !== null && (setup || targets(game).has(index))) {
      const from = selected;
      selected = null;
      run(setup ? 'junqi-swap' : 'junqi-move', { from, to: index });
    } else if (game.board[index]?.side === seat + 1) {
      selected = index;
    }
    paint(room, true);
  }
  return { paint, activate, reset: () => { selected = null; } };
}
