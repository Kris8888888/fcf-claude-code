/// 注入每个网页（含内嵌页面）的小脚本，运行在隔离环境里：网页自己的代码看不到、也改不了它。
/// 负责把网页整理成带编号的文字、按编号点击/填写，并判断一个操作算不算「提交、发送、付款、删除」。
enum BrowserScript {
    static let source = #"""
(() => {
  if (window.__fcf) return;
  const refs = new Map(), ids = new WeakMap(); let n = 0;
  const HARD = /支付|付款|结算|购买|下单|充值|转账|提现|删除|清空|注销|退订|解绑|\b(pay|buy|purchase|checkout|place order|delete|remove|erase|unsubscribe|deactivate|transfer)\b/i;
  const SOFT = /提交|发送|发布|发表|回复|评论|保存|确认|确定|同意|授权|审批|批准|驳回|通过|上架|下架|邀请|报名|预约|询盘|立即咨询|关注|点赞|移除|撤回|登录|注册|\b(submit|send|post|publish|reply|comment|save|confirm|ok|yes|agree|accept|authorize|allow|approve|reject|invite|follow|like|sign ?in|log ?in|sign ?up|register|apply|inquiry|contact now)\b/i;
  const ROLES = new Set(['button','link','tab','menuitem','menuitemcheckbox','menuitemradio','checkbox','radio','switch','option','combobox','textbox','searchbox','treeitem']);
  const clean = s => (s || '').replace(/[\uE000-\uF8FF\u200B-\u200F\uFEFF]/g, '').replace(/\s+/g, ' ').trim();
  const idOf = el => { let i = ids.get(el); if (!i) { i = ++n; ids.set(el, i); refs.set(i, new WeakRef(el)); } return i; };
  const get = i => { const el = refs.get(i)?.deref(); return el && el.isConnected ? el : null; };
  const editable = el => el.isContentEditable && !(el.parentElement && el.parentElement.isContentEditable);
  const isText = el => el.tagName === 'TEXTAREA' || el.isContentEditable || (el.tagName === 'INPUT' && !['button','submit','reset','image','checkbox','radio','file','range','color'].includes(el.type));
  const sized = el => { const r = el.getBoundingClientRect(); return r.width > 1 && r.height > 1; };

  function interactive(el, cs) {
    const t = el.tagName;
    if (t === 'A') return el.hasAttribute('href') || cs.cursor === 'pointer';
    if (t === 'INPUT') return el.type !== 'hidden';
    if (t === 'BUTTON' || t === 'SELECT' || t === 'TEXTAREA' || t === 'SUMMARY') return true;
    if (editable(el)) return true;
    if (ROLES.has(el.getAttribute('role'))) return true;
    if (el.hasAttribute('onclick')) return true;
    if (cs.cursor === 'pointer') { const p = el.parentElement; return !p || getComputedStyle(p).cursor !== 'pointer'; }
    return false;
  }
  const real = el => /^(A|BUTTON|INPUT|SELECT|TEXTAREA|SUMMARY)$/.test(el.tagName) || editable(el) || el.hasAttribute('role');
  // 截图上的位置（0~1）对应的东西
  function at(x, y) {
    let el = document.elementFromPoint(x * innerWidth, y * innerHeight);
    while (el && el.shadowRoot) { const i = el.shadowRoot.elementFromPoint(x * innerWidth, y * innerHeight); if (!i || i === el) break; el = i; }
    if (!el) return 0;
    if (el.tagName === 'IFRAME') return -1;
    return idOf(el.closest('a,button,input,select,textarea,[role],[onclick]') || el);
  }
  function fieldName(el) {
    const l = el.labels && el.labels[0] ? el.labels[0].innerText : '';
    return clean(el.getAttribute('aria-label') || l || el.placeholder || el.getAttribute('data-placeholder') || el.title || el.name || '').slice(0, 60);
  }
  function label(el) {
    if (isText(el) || el.tagName === 'SELECT' || ['checkbox','radio','file'].includes(el.type)) return fieldName(el);
    const by = el.getAttribute('aria-labelledby'), b = by && el.getRootNode().getElementById?.(by.split(' ')[0]);
    let s = clean(el.innerText) || clean(el.value) || clean(el.getAttribute('aria-label')) || clean(b && b.innerText) || clean(el.title);
    if (!s) { const g = el.querySelector('img[alt],[title],[aria-label],svg title'); if (g) s = clean(g.getAttribute('alt') || g.getAttribute('title') || g.getAttribute('aria-label') || g.textContent); }
    if (!s) s = clean((el.id + ' ' + (typeof el.className === 'string' ? el.className : '')).split(' ').filter(c => /send|submit|delete|remove|close|search|next|prev|menu|download|like|pay/i.test(c)).join(' '));
    return s.slice(0, 120);
  }
  function describe(el) {
    const t = el.tagName, r = el.getAttribute('role'), name = label(el); let kind = '可点', extra = '';
    if (t === 'A' || r === 'link') { kind = '链接'; }
    else if (t === 'SELECT') { kind = '下拉框'; extra = ' 当前：' + clean(el.selectedOptions[0]?.text) + ' 可选：' + [...el.options].slice(0, 30).map(o => clean(o.text)).join(' / '); }
    else if (el.type === 'checkbox' || el.type === 'radio') { kind = el.type === 'radio' ? '单选' : '勾选'; extra = el.checked ? ' 已选' : ' 未选'; }
    else if (el.type === 'file') kind = '选择文件';
    else if (el.type === 'password') { kind = '密码框'; extra = el.value ? ' 已填' : ' 未填'; }
    else if (isText(el)) { kind = '输入框'; const v = clean(el.isContentEditable ? el.innerText : el.value); extra = v ? ' 内容：' + v.slice(0, 200) : ''; }
    else if (t === 'BUTTON' || t === 'INPUT' || r === 'button') kind = '按钮';
    else if (r === 'tab') kind = '标签';
    if (el.disabled || el.getAttribute('aria-disabled') === 'true') extra += ' 不可用';
    if (el.getAttribute('aria-selected') === 'true' || el.getAttribute('aria-current')) extra += ' 当前';
    if (el.getAttribute('aria-expanded')) extra += el.getAttribute('aria-expanded') === 'true' ? ' 已展开' : ' 未展开';
    return `[${kind} ${idOf(el)}${name ? ' ' + name : ''}${extra}]`;
  }

  const SKIP = new Set(['SCRIPT','STYLE','NOSCRIPT','TEMPLATE','HEAD','META','LINK','SVG','svg','CANVAS']);
  function outline() {
    const out = []; let line = '';
    const br = () => { const s = clean(line); if (s) out.push(s); line = ''; };
    const walk = node => {
      if (node.nodeType === 3) { line += node.nodeValue; return; }
      if (node.nodeType !== 1 || SKIP.has(node.tagName) || node.id === '__fcf_ring') return;
      const cs = getComputedStyle(node);
      if (cs.display === 'none') return;
      const small = node.tagName === 'INPUT' && ['checkbox','radio','file'].includes(node.type);
      if (cs.visibility !== 'visible' && !small) { for (const c of node.children) walk(c); return; }
      const block = !/^(inline|contents)/.test(cs.display) || node.tagName === 'BR';
      const cell = cs.display === 'table-cell';
      if (cell) line += ' | '; else if (block) br();
      const h = /^H([1-6])$/.exec(node.tagName); if (h) line += '#'.repeat(+h[1]) + ' ';
      if (interactive(node, cs) && (small || sized(node))) {
        // 整张卡片可点、里面还有别的按钮：先标编号，再接着往里走
        const nested = !isText(node) && node.tagName !== "SELECT" && node.querySelector('a[href],button,input,select,textarea');
        if (nested && !label(node)) kids(node);
        else if (!nested && !real(node, cs) && !label(node)) kids(node);   // 没有名字的图标：编号只会刷屏，要点就按截图位置点
        else if (nested) { line += ` [可点 ${idOf(node)}] `; kids(node); } else line += ' ' + describe(node) + ' ';
      } else if (node.tagName === 'IMG') { const a = clean(node.alt); if (a) line += ` （图：${a.slice(0, 80)}） `; }
      else kids(node);
      if (block && !cell) br();
    };
    const kids = node => {
      if (node.shadowRoot) for (const c of node.shadowRoot.childNodes) walk(c);
      if (node.tagName === 'SLOT') { const a = node.assignedNodes(); if (a.length) { a.forEach(walk); return; } }
      if (!node.shadowRoot) for (const c of node.childNodes) walk(c);
    };
    if (document.body) walk(document.body); br();
    return out.join('\n');
  }

  function searchLike(el, form) {
    const t = [el && el.type, el && el.name, el && el.placeholder, el && el.id, el && el.getAttribute('aria-label'), el && el.getAttribute('role'), form && form.getAttribute('role'), form && form.action, form && form.id, form && form.className].join(' ');
    if (form && form.querySelector('input[type=password],textarea')) return false;
    return /search|搜索|检索|查询|关键词|keyword|\bq\b|\bwd\b|\bkw\b|\bquery\b/i.test(t);
  }
  function formText(root) {
    return [...root.querySelectorAll('input,textarea,select,[contenteditable=""],[contenteditable=true]')].filter(e => e.type !== 'hidden' && sized(e) && isText(e) || e.tagName === 'SELECT')
      .map(e => { const v = e.type === 'password' ? (e.value ? '（密码）' : '') : e.tagName === 'SELECT' ? clean(e.selectedOptions[0]?.text) : (e.isContentEditable ? e.innerText : e.value).trim();
                  return v ? (fieldName(e) ? fieldName(e) + '：' : '') + v.slice(0, 400) : ''; }).filter(Boolean).slice(0, 12).join('\n');
  }
  // 返回 0 不用问 / 1 要问 / 2 付款删除类，每次都要问
  function risk(el, enter) {
    const form = el.form || el.closest('form');
    if (enter) {
      if (el.tagName === 'TEXTAREA' || el.isContentEditable) return 1;
      return searchLike(el, form) ? 0 : 1;
    }
    const b = el.closest('a,button,[role=button],[role=menuitem],input,label') || el;
    if (isText(b) || b.tagName === 'SELECT') return 0;
    const name = label(b), aria = clean(b.getAttribute('aria-label')), t = (name + ' ' + aria).slice(0, 160);
    const link = b.tagName === 'A' && /^https?:/i.test(b.href) && b.href.split('#')[0] !== location.href.split('#')[0];
    if (link) return name.length <= 20 && HARD.test(t) ? 2 : 0;
    if (name.length <= 40 && HARD.test(t)) return 2;
    const submit = form && (b.type === 'submit' || b.type === 'image');
    if (submit && searchLike(form.querySelector('input:not([type=hidden])'), form)) return 0;
    if (name.length <= 40 && SOFT.test(t)) return 1;
    if (submit && ((form.method || '') === 'post' || form.querySelector('textarea,input[type=password]'))) return 1;
    // 没有文字的图标按钮，页面上又有写好的内容：很可能是「发送」
    if (!name && [...document.querySelectorAll('textarea,[contenteditable=""],[contenteditable=true]')].some(e => sized(e) && clean(e.isContentEditable ? e.innerText : e.value))) return 1;
    return 0;
  }
  function info(i, enter) {
    const el = get(i); if (!el) return null;
    const form = el.form || el.closest('form,[role=dialog]');
    return { name: label(el), password: el.type === 'password', disabled: !!el.disabled, text: isText(el), href: el.closest('a[href]')?.href || '', risk: risk(el, enter), filled: formText(form || document) };
  }
  function ring(el) {
    document.getElementById('__fcf_ring')?.remove();
    const r = el.getBoundingClientRect(), d = document.createElement('div'); d.id = '__fcf_ring';
    d.style.cssText = `all:initial;position:fixed;pointer-events:none;z-index:2147483647;left:${r.left - 4}px;top:${r.top - 4}px;width:${r.width + 8}px;height:${r.height + 8}px;box-sizing:border-box;border:2px solid #3346B8;border-radius:6px`;
    document.documentElement.appendChild(d); setTimeout(() => d.remove(), 900);
  }
  function click(i, name) {
    const el = get(i); if (!el) return 'gone';
    if (label(el) !== name) return 'changed';      // 问过你之后按钮变了，不能照旧点下去
    el.scrollIntoView({ block: 'center', inline: 'center' });
    ring(el);
    setTimeout(() => {
      const r = el.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top + r.height / 2;
      const hit = document.elementFromPoint(x, y), t = hit && el.contains(hit) ? hit : el;
      const o = { bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, button: 0, detail: 1 };
      const p = { ...o, pointerId: 1, pointerType: 'mouse', isPrimary: true };
      t.dispatchEvent(new PointerEvent('pointerover', p)); t.dispatchEvent(new MouseEvent('mouseover', o)); t.dispatchEvent(new MouseEvent('mousemove', o));
      t.dispatchEvent(new PointerEvent('pointerdown', { ...p, buttons: 1 })); t.dispatchEvent(new MouseEvent('mousedown', { ...o, buttons: 1 }));
      (el.focus || (() => {})).call(el, { preventScroll: true });
      t.dispatchEvent(new PointerEvent('pointerup', p)); t.dispatchEvent(new MouseEvent('mouseup', o));
      if (typeof t.click === 'function') t.click(); else t.dispatchEvent(new MouseEvent('click', o));
    }, 60);
    return 'ok';
  }
  function type(i, text) {
    const el = get(i); if (!el) return 'gone';
    if (el.type === 'password') return 'password';
    if (el.disabled || el.readOnly) return 'readonly';
    el.scrollIntoView({ block: 'center' }); ring(el); el.focus();
    if (el.tagName === 'SELECT') {
      const o = [...el.options].find(o => clean(o.text) === clean(text)) || [...el.options].find(o => clean(o.text).includes(clean(text)));
      if (!o) return 'nooption';
      el.value = o.value;
    } else if (el.isContentEditable) {
      const s = getSelection(); s.selectAllChildren(el);
      if (text) document.execCommand('insertText', false, text); else document.execCommand('delete');
      return 'ok';
    } else if (isText(el)) {
      const proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, text);
      el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
      el.dispatchEvent(new Event('change', { bubbles: true }));
      return 'ok';
    } else return 'notext';
    el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true }));
    return 'ok';
  }
  const CODES = { Enter: 13, Escape: 27, Tab: 9, ArrowUp: 38, ArrowDown: 40, ArrowLeft: 37, ArrowRight: 39, PageUp: 33, PageDown: 34 };
  function key(i, k) {
    const el = i ? get(i) : (document.activeElement || document.body); if (!el) return 'gone';
    if (i) el.focus();
    setTimeout(() => {
      const o = { key: k, code: k, keyCode: CODES[k], which: CODES[k], bubbles: true, cancelable: true, composed: true };
      const go = el.dispatchEvent(new KeyboardEvent('keydown', o));
      if (k === 'Enter' && go) { el.dispatchEvent(new KeyboardEvent('keypress', o)); if (el.tagName === 'INPUT' && el.form) el.form.requestSubmit(); }
      el.dispatchEvent(new KeyboardEvent('keyup', o));
    }, 30);
    return 'ok';
  }
  function activeInfo() { const el = document.activeElement; return el && el !== document.body ? info(idOf(el), true) : null; }
  function scroll(dir, i) {
    if (i) { const el = get(i); if (!el) return 'gone'; el.scrollIntoView({ block: 'center' }); return 'ok'; }
    let el = document.elementFromPoint(innerWidth / 2, innerHeight / 2);
    while (el && !(el.scrollHeight > el.clientHeight + 40 && /auto|scroll/.test(getComputedStyle(el).overflowY))) el = el.parentElement;
    const t = el || document.scrollingElement || document.documentElement, h = t.clientHeight || innerHeight;
    if (dir === 'top') t.scrollTop = 0; else if (dir === 'bottom') t.scrollTop = t.scrollHeight; else t.scrollTop += (dir === 'up' ? -1 : 1) * h * 0.85;
    return `滚动位置 ${Math.round(t.scrollTop)} / ${Math.max(0, t.scrollHeight - h)}`;
  }
  const hasPassword = () => [...document.querySelectorAll('input[type=password]')].some(sized);
  const pulse = () => [document.readyState, document.body ? document.body.getElementsByTagName('*').length : 0, document.body ? document.body.textContent.length : 0].join();
  window.__fcf = { at, outline, info, click, type, key, scroll, activeInfo, hasPassword, pulse };
  window.webkit.messageHandlers.fcf.postMessage('ready');
  // 后退时网页从缓存里恢复，脚本不会重跑，要再报一次
  addEventListener('pageshow', e => { if (e.persisted) window.webkit.messageHandlers.fcf.postMessage('ready'); });
})();
"""#
}
