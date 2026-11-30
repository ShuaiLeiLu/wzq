export function createPoints({ $, read, post, escapeHTML, toast, gameNames }) {
  const playerSection = $('#point-users');
  const ruleSection = $('#point-rules');
  const playerList = $('#point-user-list');
  const playerStatus = $('#point-users-status');
  const more = $('#point-users-more');
  const ruleList = $('#point-rule-list');
  const ruleStatus = $('#point-rules-status');
  const dialog = $('#point-adjust-dialog');
  const form = $('#point-adjust-form');
  const close = $('#point-adjust-close');
  const submit = form.querySelector('[type=submit]');
  const errorMessage = $('#point-adjust-error');
  const logStatus = $('#point-log-status');
  const logList = $('#point-log-list');
  const formatDate = new Intl.DateTimeFormat('zh-CN', { dateStyle: 'short', timeStyle: 'short', timeZone: 'Asia/Shanghai' });
  let admin = null, search = '', players = [], revision = 0, usersRequest = 0, rulesRequest = 0;

  async function loadUsers(append = false) {
    const current = ++usersRequest;
    const query = new URLSearchParams({ search });
    if (append) query.set('after', players.at(-1).id);
    more.hidden = true;
    if (!append) {
      players = [];
      playerList.replaceChildren();
    }
    playerStatus.textContent = '正在读取玩家积分…';
    try {
      const result = await read(`/api/admin/points/users?${query}`);
      if (current !== usersRequest) return;
      players = players.concat(result.users);
      renderUsers();
      more.hidden = !result.more;
      playerStatus.textContent = players.length ? '' : '暂无符合条件的玩家。';
    } catch (error) {
      if (current !== usersRequest) return;
      more.hidden = !append;
      playerStatus.textContent = error.message;
    }
  }

  function renderUsers() {
    playerList.innerHTML = players.map(player => `<li><div><b>${escapeHTML(player.name || '棋友')}</b>
      <small>账号 ${player.id}</small><span>可用积分 <strong>${escapeHTML(player.balance)}</strong></span></div>
      <button type="button" class="btn btn-line" data-point-user="${player.id}">调整积分</button></li>`).join('');
  }

  async function loadRules() {
    const current = ++rulesRequest;
    ruleStatus.textContent = '正在读取胜局积分…';
    try {
      const rules = await read('/api/points/rules');
      if (current !== rulesRequest) return;
      ruleList.innerHTML = Object.entries(gameNames).map(([game, name]) => `<form class="point-rule" data-point-game="${game}">
        <div class="field"><label for="points-${game}">${name}${game === 'ddz' ? '底分' : ''}</label>
        <input id="points-${game}" type="number" min="0" max="2147483647" step="1" value="${escapeHTML(rules[game])}" required></div>
        <button type="submit" class="btn btn-line" aria-label="保存${name}积分">保存</button></form>`).join('');
      ruleStatus.textContent = '';
    } catch (error) {
      if (current === rulesRequest) ruleStatus.textContent = error.message;
    }
  }

  function refresh() {
    if (admin === null) return;
    loadUsers();
    loadRules();
  }

  function show(id) {
    if (admin === id) return;
    admin = id;
    revision++;
    usersRequest++;
    rulesRequest++;
    if (dialog.open) dialog.close();
    $('#point-rules-link').hidden = playerSection.hidden = ruleSection.hidden = admin === null;
    ruleList.replaceChildren();
    playerList.replaceChildren();
    $('#point-search-form').reset();
    search = '';
    players = [];
    refresh();
  }

  $('#point-search-form').addEventListener('submit', event => {
    event.preventDefault();
    search = $('#point-search').value.trim();
    loadUsers();
  });
  more.addEventListener('click', () => loadUsers(true));

  ruleList.addEventListener('submit', async event => {
    event.preventDefault();
    const row = event.target;
    const game = row.dataset.pointGame;
    const input = row.querySelector('input');
    const button = row.querySelector('button');
    const current = rulesRequest;
    const points = input.valueAsNumber;
    ruleStatus.textContent = `正在保存${gameNames[game]}积分…`;
    input.disabled = button.disabled = true;
    try {
      await post('/api/admin/points/rules', { game, points });
      if (current === rulesRequest) ruleStatus.textContent = `${gameNames[game]}积分已保存。`;
    } catch (error) {
      if (current === rulesRequest) ruleStatus.textContent = error.message;
    } finally { input.disabled = button.disabled = false; }
  });

  const adjustmentPath = id => `/api/admin/points/users/${id}/adjustments`;
  let activePlayer, failedRequest;
  playerList.addEventListener('click', async event => {
    const button = event.target.closest('button[data-point-user]');
    if (!button) return;
    const player = players.find(item => item.id === Number(button.dataset.pointUser));
    if (!player) return;
    activePlayer = player;
    $('#point-adjust-player').textContent = `${player.name || '棋友'} · 账号 ${player.id} · 可用积分 ${player.balance}`;
    form.reset();
    errorMessage.hidden = true;
    logList.replaceChildren();
    logStatus.textContent = '正在读取调整记录…';
    dialog.showModal();
    $('#point-amount').focus();
    try {
      const changes = await read(adjustmentPath(player.id));
      if (!dialog.open || activePlayer !== player) return;
      logList.innerHTML = changes.map(row => `<li><div><b>${row.delta > 0 ? '+' : ''}${row.delta} 积分</b>
        <p>${escapeHTML(row.reason)}</p><small>${formatDate.format(new Date(row.created_at))} · 管理员 ${row.admin_id} · 调整后余额 ${escapeHTML(row.balance)}</small></div></li>`).join('');
      logStatus.textContent = changes.length ? '' : '暂无人工调整记录。';
    } catch (error) {
      if (dialog.open && activePlayer === player) logStatus.textContent = error.message;
    }
  });
  close.addEventListener('click', () => dialog.close());
  dialog.addEventListener('cancel', event => { if (submit.disabled) event.preventDefault(); });
  dialog.addEventListener('close', () => { if (!dialog.open) activePlayer = null; });

  form.addEventListener('submit', async event => {
    event.preventDefault();
    const player = activePlayer;
    if (!player || submit.disabled) return;
    const current = revision;
    const amount = $('#point-amount').valueAsNumber;
    const delta = $('#point-operation').value === 'add' ? amount : -amount;
    const reason = $('#point-reason').value.trim();
    const key = `point-adjustment-${admin}-${player.id}`;
    const payload = JSON.stringify([delta, reason]);
    let request = failedRequest?.key === key && failedRequest.payload === payload ? failedRequest.request : crypto.randomUUID().replaceAll('-', '');
    try {
      const previous = JSON.parse(sessionStorage.getItem(key));
      if (previous?.payload === payload) request = previous.request;
      sessionStorage.setItem(key, JSON.stringify({ payload, request }));
    } catch { /* The dialog still supports retry when storage is blocked. */ }
    submit.disabled = close.disabled = true;
    submit.textContent = '正在调整…';
    errorMessage.hidden = true;
    try {
      const result = await post(adjustmentPath(player.id), { request, delta, reason });
      failedRequest = null;
      try { sessionStorage.removeItem(key); } catch { /* Storage is optional. */ }
      if (current !== revision) return;
      const row = players.find(item => item.id === player.id);
      if (row) row.balance = result.balance;
      dialog.close();
      renderUsers();
      playerList.querySelector(`[data-point-user="${player.id}"]`)?.focus();
      toast('积分调整已保存。');
    } catch (error) {
      failedRequest = { key, payload, request };
      if (current !== revision) return;
      errorMessage.textContent = error.message;
      errorMessage.hidden = false;
    } finally {
      submit.disabled = close.disabled = false;
      submit.textContent = '确认调整';
    }
  });

  return { show, refresh };
}
