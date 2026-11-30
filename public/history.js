import { JUNQI_REASONS, junqiCoordinate } from './junqi.js';
import { XIANGQI_PIECES, XIANGQI_REASONS, xiangqiCoordinate } from './xiangqi.js';
import { goCoordinate } from './go.js';

const dialog = document.querySelector('#history-dialog');
const form = document.querySelector('#history-filter');
const content = document.querySelector('#history-content');
const stateBox = document.querySelector('#history-state');
const status = document.querySelector('#history-status');
const hint = document.querySelector('#history-hint');
const toggle = document.querySelector('#history-toggle');
const listTitle = document.querySelector('#history-list-title');
const back = document.querySelector('#history-back');
const prev = document.querySelector('#history-prev');
const next = document.querySelector('#history-next');
const clock = new Intl.DateTimeFormat('zh-CN', { timeZone: 'Asia/Shanghai', hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: false });
const gameName = game => ({ ddz: '斗地主', go: '围棋', xiangqi: '象棋', junqi: '军棋', gomoku: '五子棋' })[game];
const stateNames = { active: '进行中', interrupted: '已中止', finished: '已结束', legacy: '旧版计分记录' };
const ranks = ['3','4','5','6','7','8','9','10','J','Q','K','A','2'];
const cardName = card => card >= 52 ? ['小王','大王'][card - 52] : '♠♥♣♦'[card % 4] + ranks[Math.floor(card / 4)];
const square = index => String.fromCharCode(65 + index % 15) + (Math.floor(index / 15) + 1);
let filters, pages, cursor, matchId, request;

function element(tag, text, className) {
  const node = document.createElement(tag);
  node.textContent = text;
  if (className) node.className = className;
  return node;
}

function showStatus(title = '', message = '') {
  stateBox.hidden = !title;
  status.textContent = title;
  hint.textContent = message;
}

function matchInfo(match) {
  const info = element('span', '', 'history-meta');
  const items = [match.day, match.started ? clock.format(match.started) : '',
    match.game !== dialog.dataset.game && gameName(match.game),
    match.room && match.room !== dialog.dataset.room && '房间 ' + match.room, match.mode];
  for (const item of items.filter(Boolean)) info.append(element('span', item));
  return info;
}

function matchTitle(match) {
  return match.players.filter(Boolean).join(' / ') || gameName(match.game) + '对局';
}

function matchResult(match) {
  const result = element('span', match.result || stateNames[match.status], 'history-result');
  if (match.status === 'active') result.classList.add('active');
  return result;
}

function eventText(event, match) {
  const d = event.detail || {};
  const player = event.seat == null ? '' : match.players[event.seat];
  const color = player && match.game !== 'ddz' ? (match.game === 'junqi' ? ['红方','蓝方'] : match.game === 'xiangqi' ? ['红方','黑方'] : ['黑棋','白棋'])[event.seat] : '';
  const parts = [color, player, event.action];
  if (d.message) parts.push(d.message);
  if (Number.isInteger(d.index)) parts.push(match.game === 'go' ? goCoordinate(d.index) : square(d.index));
  if (match.game === 'xiangqi' && Number.isInteger(d.from) && Number.isInteger(d.to)) {
    parts.push(`${XIANGQI_PIECES[d.piece] ?? ''} ${xiangqiCoordinate(d.from)} → ${xiangqiCoordinate(d.to)}`);
    if (d.taken) parts.push(`吃 ${XIANGQI_PIECES[d.taken]}`);
    if (d.check) parts.push('将军');
  }
  if (match.game === 'junqi' && Number.isInteger(d.from) && Number.isInteger(d.to)) {
    parts.push(`${junqiCoordinate(d.from)} → ${junqiCoordinate(d.to)}`);
  }
  if (d.captured?.length) parts.push('提子 ' + d.captured.map(goCoordinate).join('、'));
  if (d.score) parts.push(`黑 ${d.score[0]} 点，白 ${d.score[1]} 点（含贴点）`);
  if (d.cards) parts.push(d.cards.map(cardName).join(' '));
  if (Number.isInteger(d.left)) parts.push('剩 ' + d.left + ' 张');
  if (d.reason) parts.push(match.game === 'junqi' ? JUNQI_REASONS[d.reason] : match.game === 'xiangqi' ? XIANGQI_REASONS[d.reason] : ({ score:'数子', resign:'认输', line:'五子连线', timeout:'落子超时', left:'棋手离开', draw:'棋盘已满' })[d.reason]);
  if (d.line?.length) parts.push(d.line.map(square).join('、'));
  if (Number.isInteger(d.winnerSeat)) parts.push(match.players[d.winnerSeat] + ' 先出完手牌');
  if (d.multiplier) parts.push(d.multiplier + ' 倍');
  if (d.spring) parts.push(d.spring === 'spring' ? '春天' : '反春');
  if (d.counts) parts.push(match.players.map((name, seat) => name + ' 剩 ' + d.counts[seat] + ' 张').join('，'));
  if (d.deltas) parts.push('牌局分 ' + d.deltas.map(n => n > 0 ? '+' + n : n).join(' / '));
  return parts.filter(Boolean).join(' · ');
}

function detail(match) {
  const head = element('div', '', 'history-detail-head');
  head.append(element('h3', matchTitle(match)), matchResult(match), matchInfo(match));
  content.append(head);
  if (match.status === 'legacy') content.append(element('p', '旧版只保存了计分日期和编号。', 'history-legacy'));
  for (const event of match.events) {
    const line = element('div', '', 'history-event');
    line.append(element('time', clock.format(event.at_ms)), element('span', eventText(event, match)));
    content.append(line);
  }
  content.append(element('small', '对局编号 ' + match.id, 'history-id'));
}

function list(data) {
  cursor = data.next;
  next.hidden = !cursor;
  if (!data.matches.length) showStatus('暂无符合条件的对局', '可以调整筛选条件，或稍后刷新。');
  for (const match of data.matches) {
    const row = element('button', '', 'history-row');
    row.type = 'button';
    const summary = element('span', '', 'history-summary');
    summary.append(element('strong', matchTitle(match)), matchInfo(match));
    row.append(summary, matchResult(match));
    row.addEventListener('click', () => { matchId = match.id; load(); });
    content.append(row);
  }
}

async function load() {
  request?.abort();
  const current = new AbortController();
  request = current;
  back.hidden = !matchId || !filters;
  prev.hidden = Boolean(matchId) || pages.length < 2;
  next.hidden = true;
  listTitle.hidden = Boolean(matchId);
  toggle.hidden = Boolean(matchId);
  form.hidden = Boolean(matchId) || toggle.getAttribute('aria-expanded') !== 'true';
  showStatus('正在读取记录…');
  content.replaceChildren();
  const params = new URLSearchParams(filters);
  if (pages.at(-1)) params.set('before', pages.at(-1));
  try {
    const url = matchId ? '/api/history/' + matchId : '/api/history?' + params;
    const response = await fetch(url, {signal: current.signal});
    if (!response.ok) throw new Error('读取失败');
    const data = await response.json();
    if (request !== current || !dialog.open) return;
    showStatus();
    if (matchId) detail(data); else list(data);
  } catch {
    if (!current.signal.aborted) showStatus('记录暂时无法加载', '请稍后点击刷新，重新读取记录。');
  }
}

function search() {
  filters = [...new FormData(form)].filter(([, value]) => value);
  matchId = null;
  pages = [null];
  load();
}

export function openHistory(game, room, name) {
  form.reset();
  form.elements.room.value = room || '';
  form.elements.game.value = ['ddz','gomoku','go'].includes(game) ? game : '';
  dialog.dataset.room = room;
  dialog.dataset.game = game;
  document.querySelector('#history-context').textContent = [gameName(game), name, '#' + room].filter(Boolean).join(' · ');
  listTitle.textContent = '房间对局';
  toggle.setAttribute('aria-expanded', 'false');
  dialog.showModal();
  search();
}

export function openHistoryMatch(id) {
  delete dialog.dataset.game;
  delete dialog.dataset.room;
  document.querySelector('#history-context').textContent = '';
  filters = null;
  pages = [null];
  matchId = id;
  dialog.showModal();
  load();
}

toggle.addEventListener('click', () => {
  form.hidden = !form.hidden;
  toggle.setAttribute('aria-expanded', String(!form.hidden));
});
form.addEventListener('submit', event => {
  event.preventDefault();
  listTitle.textContent = '查询结果';
  search();
});
prev.addEventListener('click', () => { pages.pop(); load(); });
next.addEventListener('click', () => { if (cursor) { pages.push(cursor); load(); } });
back.addEventListener('click', () => { matchId = null; load(); });
document.querySelector('#history-refresh').addEventListener('click', load);
document.querySelector('#history-close').addEventListener('click', () => dialog.close());
dialog.addEventListener('close', () => request?.abort());
