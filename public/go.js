export const GO_COLUMNS = 'ABCDEFGHJKLMNOPQRST';
export const GO_SIZE = GO_COLUMNS.length;
export const GO_FACTS = '围棋 · 19 路 · 白方加 7.5 点';
export const GO_RULES = '<p>19 路分先对局，黑棋先行，每手不限时。</p><ul><li>棋子上下左右相连成块。相邻的空点是气，落子后先提掉对方无气的棋块。禁止自杀和重复之前的盘面。</li><li>轮到你时可以停一手。双方连续停一手后进入数子，点击棋块可标记或取消死子。对死活有争议时，任一方都可以选择继续对弈。</li><li>双方确认同一盘面后结算。每颗活子和每个仅由己方围住的空点各计 1 点，双方共围的空点不计。白方加 7.5 点，总点数多者胜。</li><li>可以中途认输。断线后保留座位 45 秒，超时离开判负。</li><li>开局时已登录的棋手，胜局按当前规则获得积分，负局记 0 分。积分计入永久余额与每日总榜，胜负场次照常统计。</li></ul><p>对局模块来自 GameNest。<a href="/licenses/gamenest" target="_blank" rel="noopener">开源许可</a></p>';

export function goCoordinate(index) {
  return GO_COLUMNS[index % GO_SIZE] + (GO_SIZE - Math.floor(index / GO_SIZE));
}

export function goScore(game) {
  return `黑 ${game.score[0]} 点 · 白 ${game.score[1]} 点（含贴点）`;
}

export function goMessage(room) {
  const { game, seat } = room;
  if (game?.status === 'finished' && game.reason !== 'left') {
    return ['trophy', `${game.winner === 1 ? '黑棋' : '白棋'}获胜`, game.reason === 'score'
      ? goScore(game) : `${game.winner === 1 ? '白棋' : '黑棋'}认输。`];
  }
  if (game?.status === 'scoring') {
    const note = seat === -1 ? '双方正在核对死活和点数。'
      : game.confirmed[seat] ? '你已确认，等待对方核对。'
      : '点击棋块标记或取消死子，核对点数后确认。对死活有争议可继续对弈。';
    return ['grid', '双方数子', note];
  }
  if (game?.status !== 'playing') return null;
  const color = game.turn === 1 ? '黑棋' : '白棋';
  const lastPass = game.passes === 1 ? `${game.turn === 1 ? '白棋' : '黑棋'}已停一手。再次停一手将进入数子。` : '';
  const title = seat === -1 ? `正在观战 · ${color}落子` : seat + 1 === game.turn ? '轮到你落子' : '等待对方落子';
  const note = seat + 1 === game.turn ? '点击空交叉点，或用方向键选择、回车落子。' : '落子和提子会实时显示在棋盘上。';
  return ['grid', title, lastPass || note];
}
