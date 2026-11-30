export function createRewards({ $, post, escapeHTML, toast }) {
  const page = $('#reward-page');
  const editor = $('#prize-editor');
  const confirm = $('#redeem-dialog');
  const message = $('#reward-message');
  const isVoucher = prize => prize?.category === '兑换券';
  let view, account, catalog, selected, request, orders = [], revision = 0;
  const admin = () => view === 'admin';

  async function read(path) {
    const response = await fetch(path, { signal: AbortSignal.timeout(10000) });
    const data = await response.json();
    if (!response.ok) throw new Error(data.error || '读取失败，请刷新重试。');
    return data;
  }

  function renderPrizes() {
    const { balance, prizes } = catalog;
    $('#reward-balance').hidden = balance === null || admin();
    $('#reward-balance strong').textContent = balance ?? '';
    $('#prize-section').hidden = false;
    $('#prize-new').hidden = !admin();
    $('#prize-list').innerHTML = prizes.map(p => {
      const disabled = !admin() && (p.stock === 0 || balance === null || balance < p.cost);
      const label = admin() ? '编辑' : p.stock === 0 ? '已兑完' : balance === null ? '登录后兑换' : balance < p.cost ? '积分不足' : '兑换';
      return `<li><div><small>${[p.name === p.category ? '' : escapeHTML(p.category), admin() ? (p.active ? '已上架' : '已下架') : ''].filter(Boolean).join(' · ')}</small>
        <b>${escapeHTML(p.name)}</b><p>${escapeHTML(p.description)}</p>
        <small>${p.cost} 积分 / 件${p.stock === null ? '' : ` · 剩余 ${p.stock} ${isVoucher(p) ? '个码' : '件'}`}</small></div>
        <button type="button" class="btn ${admin() ? 'btn-line' : 'btn-gold'}" data-prize="${p.id}" ${disabled ? 'disabled' : ''}>${label}</button></li>`;
    }).join('') || `<li>${admin() ? '还没有奖品。新增奖品后即可设置兑换积分。' : '暂无上架奖品。'}</li>`;
  }

  function renderOrders(more) {
    $('#order-section').hidden = false;
    $('#order-more').hidden = !more;
    $('#order-list').innerHTML = orders.map(o => {
      const date = new Date(o.created_at).toLocaleString('zh-CN', { dateStyle: 'short', timeStyle: 'short', timeZone: 'Asia/Shanghai' });
      const voucher = isVoucher(o);
      const status = o.fulfilled_at ? '已发放' : (voucher ? '等待补充兑换码' : '待发放');
      return `<li><div><b>${escapeHTML(o.name)}</b><span>${escapeHTML(o.category)} · ${o.cost} 积分 · ${status}</span>
        <small>#${o.id} · ${date}${admin() ? ' · 用户 ' + o.user_id : ''}</small>
        ${!admin() && o.code ? `<div class="reward-code"><code aria-label="兑换码">${escapeHTML(o.code)}</code>
          <div><button type="button" class="text-link" data-copy-code="${o.id}">复制兑换码</button>
          <a href="https://zhisuanapi.cn/redeem" target="_blank" rel="noopener noreferrer">去智算使用</a></div></div>` : ''}</div>
        ${admin() && !voucher && !o.fulfilled_at ? `<button type="button" class="btn btn-line" data-fulfill="${o.id}">标记已发放</button>` : ''}</li>`;
    }).join('') || '<li>暂无兑换记录。</li>';
  }

  async function loadOrders(current, append) {
    const cursor = append ? '?before=' + orders.at(-1).id : '';
    const result = await read((admin() ? '/api/admin/orders' : '/api/rewards/orders') + cursor);
    if (current !== revision) return;
    orders = append ? orders.concat(result.orders) : result.orders;
    renderOrders(result.more);
  }

  async function refresh() {
    const current = ++revision;
    if (!view) return;
    message.textContent = '正在读取…';
    try {
      const data = await read(admin() ? '/api/admin/prizes' : '/api/rewards');
      if (current !== revision) return;
      catalog = data;
      renderPrizes();
      message.textContent = !account && !admin() ? '登录后可查看余额并兑换奖品。' : '';
      if (account) await loadOrders(current, false);
    } catch (error) {
      if (current === revision) message.textContent = error.message;
    }
  }

  function show(next, profile) {
    const changed = next !== view || profile?.id !== account?.id || profile?.admin !== account?.admin;
    if (!changed) return;
    view = next;
    account = profile;
    revision++;
    for (const dialog of [editor, confirm]) if (dialog.open) dialog.close();
    page.hidden = !view;
    catalog = null;
    orders = [];
    $('#prize-section').hidden = $('#order-section').hidden = $('#reward-balance').hidden = true;
    $('#prize-list').replaceChildren();
    $('#order-list').replaceChildren();
    if (!view) return;
    $('#reward-title').textContent = admin() ? '奖品管理' : '积分兑换';
    $('#reward-subtitle').textContent = admin() ? '设置奖品类型、库存和每件所需积分。' : '对战游戏共用积分，余额永久保留。';
    $('#orders-title').textContent = admin() ? '用户兑换记录' : '我的兑换记录';
    $('#prizes-title').textContent = admin() ? '奖品设置' : '可兑换奖品';
    $('#reward-manage').hidden = admin() || !account?.admin;
    $('#reward-login').hidden = Boolean(account);
    refresh();
  }

  function edit(p) {
    selected = p;
    $('#editor-title').textContent = p ? '编辑奖品' : '新增奖品';
    $('#prize-name').value = p && p.name !== p.category ? p.name : '';
    $('#prize-category').value = p?.category ?? '';
    $('#prize-types').innerHTML = [...new Set(['兑换券', ...catalog.prizes.map(item => item.category)])]
      .map(category => `<option value="${escapeHTML(category)}"></option>`).join('');
    $('#prize-desc').value = p?.description ?? '';
    $('#prize-cost').value = p?.cost ?? '';
    $('#prize-stock').value = p?.stock ?? '';
    $('#prize-codes').value = '';
    showFulfillmentFields();
    $('#prize-active').checked = p?.active ?? true;
    $('#prize-error').hidden = true;
    editor.showModal();
    $('#prize-category').focus();
  }

  function showFulfillmentFields() {
    const voucher = $('#prize-category').value.trim() === '兑换券';
    $('#prize-stock-field').hidden = voucher;
    $('#prize-code-field').hidden = !voucher;
  }
  $('#prize-category').addEventListener('input', showFulfillmentFields);
  editor.addEventListener('close', () => { $('#prize-codes').value = ''; });

  // Keep the same request if a response is lost, including after a reload.
  function requestKey(p) { return `reward-request-${account.id}-${p.id}-${p.cost}`; }
  function exchange(p) {
    selected = p;
    const key = requestKey(p);
    request = Array.from(crypto.getRandomValues(new Uint8Array(16)), b => b.toString(16).padStart(2, '0')).join('');
    try {
      request = sessionStorage.getItem(key) || request;
      sessionStorage.setItem(key, request);
    } catch { /* The open confirmation still retains its request ID. */ }
    $('#redeem-copy').textContent = `使用 ${p.cost} 积分兑换 1 件「${p.name}」？当前可用 ${catalog.balance} 积分。`;
    $('#redeem-error').hidden = true;
    confirm.showModal();
  }

  $('#prize-list').addEventListener('click', event => {
    const button = event.target.closest('button[data-prize]');
    if (!button || button.disabled) return;
    const p = catalog.prizes.find(item => item.id === Number(button.dataset.prize));
    if (p) admin() ? edit(p) : exchange(p);
  });
  $('#prize-new').addEventListener('click', () => edit(null));
  $('#reward-refresh').addEventListener('click', refresh);
  for (const dialog of [editor, confirm]) {
    for (const close of dialog.querySelectorAll('[data-dismiss]')) close.onclick = () => dialog.close();
    dialog.addEventListener('cancel', e => { if (dialog.querySelector('[type=submit]').disabled) e.preventDefault(); });
  }

  async function submit(event, dialog, errorNode, action) {
    event.preventDefault();
    const buttons = [...dialog.querySelectorAll('button')];
    if (buttons.some(b => b.disabled)) return;
    buttons.forEach(b => { b.disabled = true; });
    errorNode.hidden = true;
    const current = revision;
    try {
      const notice = await action();
      if (current !== revision) return;
      dialog.close();
      toast(notice);
      await refresh();
    } catch (error) {
      if (current !== revision) return;
      if (error.status === 409 && dialog === confirm) {
        dialog.close();
        toast(error.message);
        await refresh();
      } else {
        errorNode.textContent = error.message;
        errorNode.hidden = false;
      }
    } finally { buttons.forEach(b => { b.disabled = false; }); }
  }

  $('#prize-form').onsubmit = e => submit(e, editor, $('#prize-error'), async () => {
    const category = $('#prize-category').value.trim();
    const codes = category === '兑换券' ? $('#prize-codes').value.split(/\r?\n/).map(code => code.trim()).filter(Boolean) : [];
    const result = await post('/api/admin/prizes', {
      id: selected?.id, version: selected?.version, name: $('#prize-name').value, category, codes,
      description: $('#prize-desc').value, cost: $('#prize-cost').valueAsNumber,
      stock: $('#prize-stock').value === '' ? null : $('#prize-stock').valueAsNumber, active: $('#prize-active').checked
    });
    const skipped = codes.length - result.imported;
    if (codes.length) return `奖品已保存，新增 ${result.imported} 个兑换码${skipped > 0 ? `，跳过 ${skipped} 个重复码` : ''}。`;
    return '奖品设置已保存。';
  });
  $('#redeem-form').onsubmit = e => submit(e, confirm, $('#redeem-error'), async () => {
    const key = requestKey(selected);
    const voucher = isVoucher(selected);
    const receipt = await post('/api/rewards/redeem', { prize: selected.id, cost: selected.cost, request });
    try { sessionStorage.removeItem(key); } catch { /* Storage is optional. */ }
    return voucher ? '兑换成功，请在「我的兑换记录」里复制兑换码。' : `兑换成功，订单 #${receipt.id}。`;
  });
  $('#order-list').addEventListener('click', async event => {
    const copy = event.target.closest('button[data-copy-code]');
    if (copy) {
      const code = orders.find(o => o.id === Number(copy.dataset.copyCode))?.code;
      if (!code) return;
      try {
        await navigator.clipboard.writeText(code);
        toast('已复制兑换码。');
      } catch { toast('请选中兑换码后手动复制。'); }
      return;
    }
    const button = event.target.closest('button[data-fulfill]');
    if (!button || button.disabled) return;
    button.disabled = true;
    const current = revision;
    try {
      await post('/api/admin/fulfill', { id: Number(button.dataset.fulfill) });
      if (current === revision) await refresh();
    } catch (error) { if (current === revision) message.textContent = error.message; }
    finally { button.disabled = false; }
  });
  $('#order-more').onclick = async event => {
    const button = event.currentTarget;
    button.disabled = true;
    const current = revision;
    try { await loadOrders(current, true); }
    catch (error) { if (current === revision) message.textContent = error.message; }
    finally { button.disabled = false; }
  };
  return { show };
}
