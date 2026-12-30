import Foundation

/// Shell-owned cheat menu overlay (generic MV/MZ), injected at
/// document start but only built when the user opens it from the
/// shell menu (window.__rmOpenCheatMenu). Replaces porter-added
/// cheat menus that are stripped by the scheme handler: everything
/// here only mutates in-memory game state through the engine's own
/// objects, so saving still goes through the game's save system.
/// Every action is try/catch-guarded and checks the engine objects
/// exist first; results show in the overlay and the diagnostics log.
enum CheatMenuJS {
    static let script = #"""
(function() {
  if (window.__rmOpenCheatMenu) return;
  var root = null;
  var resultEl = null;
  var listEl = null;
  var tab = 'main';
  var searchText = '';
  var selectedVar = null;

  function log(msg, level) {
    if (window.__rmDiag) window.__rmDiag('cheat: ' + msg, level);
  }
  function say(msg) {
    if (resultEl) resultEl.textContent = msg;
    log(msg);
  }
  function fail(what, e) {
    var msg = what + ' 失败: ' + (e && e.message ? e.message : e);
    if (resultEl) resultEl.textContent = msg;
    log(msg, 'error');
  }
  function el(tag, css, text) {
    var n = document.createElement(tag);
    if (css) n.style.cssText = css;
    if (text != null) n.textContent = text;
    return n;
  }
  var BTN = 'min-height:44px;padding:8px 12px;margin:4px;border-radius:10px;' +
    'border:1px solid rgba(255,255,255,0.35);background:rgba(255,255,255,0.10);' +
    'color:#fff;font-size:15px;-webkit-tap-highlight-color:transparent;';
  var BTN_ON = BTN + 'background:rgba(60,160,90,0.55);';
  function button(label, fn, on) {
    var b = el('button', on ? BTN_ON : BTN, label);
    b.onclick = function(ev) {
      if (ev && ev.stopPropagation) ev.stopPropagation();
      try { fn(); } catch (e) { fail(label, e); }
    };
    return b;
  }
  function party() {
    return (window.$gameParty && $gameParty.members) ? $gameParty : null;
  }

  // ---- actions -------------------------------------------------
  function gainGold(amount) {
    var p = party();
    if (!p || typeof p.gainGold !== 'function') {
      say('金钱: 引擎未就绪（先进游戏再开作弊菜单）'); return;
    }
    p.gainGold(amount);
    say('金钱 +' + amount + '，现在 ' + p.gold());
  }
  function setGold(target) {
    var p = party();
    if (!p || typeof p.gainGold !== 'function') {
      say('金钱: 引擎未就绪'); return;
    }
    p.gainGold(target - p.gold());
    say('金钱已设为 ' + p.gold());
  }
  function recoverAll() {
    var p = party();
    if (!p) { say('回复: 引擎未就绪'); return; }
    var n = 0;
    p.members().forEach(function(a) {
      if (a && a.recoverAll) { a.recoverAll(); n++; }
    });
    say('全队回复完成（' + n + ' 人）');
  }
  function levelUp(max) {
    var p = party();
    if (!p) { say('升级: 引擎未就绪'); return; }
    var parts = [];
    p.members().forEach(function(a) {
      if (!a || typeof a.changeLevel !== 'function') return;
      var cap = (typeof a.maxLevel === 'function') ? a.maxLevel() : 99;
      var target = max ? cap : Math.min(cap, (a.level || 1) + 1);
      a.changeLevel(target, false);
      parts.push((a.name ? a.name() : '?') + ' Lv' + a.level);
    });
    say((max ? '全队满级: ' : '全队升 1 级: ') + parts.join('、'));
  }
  function gainAllItems() {
    var p = party();
    if (!p || typeof p.gainItem !== 'function') {
      say('物品: 引擎未就绪'); return;
    }
    var queue = [];
    [['物品', window.$dataItems], ['武器', window.$dataWeapons],
     ['防具', window.$dataArmors]].forEach(function(pair) {
      var arr = pair[1];
      if (!arr) return;
      for (var i = 1; i < arr.length; i++) {
        if (arr[i] && arr[i].name) queue.push(arr[i]);
      }
    });
    if (!queue.length) { say('物品: 数据库为空或未加载'); return; }
    var total = queue.length, done = 0;
    say('全部物品/武器/防具各 +1: 0/' + total + ' …');
    (function batch() {
      // Chunked so thousands of entries never freeze a frame.
      var end = Math.min(queue.length, done + 200);
      for (; done < end; done++) {
        try { p.gainItem(queue[done], 1, false); } catch (e) {}
      }
      if (done < total) {
        if (resultEl) {
          resultEl.textContent =
            '全部物品/武器/防具各 +1: ' + done + '/' + total + ' …';
        }
        setTimeout(batch, 0);
      } else {
        say('全部物品/武器/防具各 +1 完成（共 ' + total + ' 种）');
      }
    })();
  }
  function installSpeedHook() {
    if (window.__rmCheatSpeedHooked) return true;
    var sm = window.SceneManager;
    if (!sm) return false;
    // MV drives frames via updateMain, MZ via update. Calling the
    // original extra times per rAF is the standard speed hack and
    // works on both; 1x is a plain passthrough.
    var name = (typeof sm.updateMain === 'function') ? 'updateMain'
             : (typeof sm.update === 'function') ? 'update' : null;
    if (!name) return false;
    var orig = sm[name];
    sm[name] = function() {
      var r = orig.apply(this, arguments);
      var speed = window.__rmCheatSpeed || 1;
      for (var i = 1; i < speed; i++) orig.apply(this, arguments);
      return r;
    };
    window.__rmCheatSpeedHooked = true;
    return true;
  }
  function setSpeed(n) {
    if (!installSpeedHook()) { say('倍速: 引擎未就绪'); return; }
    window.__rmCheatSpeed = n;
    say('倍速: ' + n + 'x');
    render();
  }
  function toggleEncounter() {
    var sys = window.$gameSystem;
    if (!sys || typeof sys.isEncounterEnabled !== 'function') {
      say('无遇敌: 引擎未就绪'); return;
    }
    if (sys.isEncounterEnabled()) {
      if (sys.disableEncounter) sys.disableEncounter();
      say('无遇敌: 开（不再随机遇敌）');
    } else {
      if (sys.enableEncounter) sys.enableEncounter();
      say('无遇敌: 关（恢复随机遇敌）');
    }
    render();
  }
  function openSave() {
    if (!window.SceneManager || !window.Scene_Save) {
      say('随时存档: 引擎未就绪'); return;
    }
    try {
      if (window.$gameSystem && $gameSystem.enableSave) {
        $gameSystem.enableSave();
      }
    } catch (e) {}
    close();
    SceneManager.push(Scene_Save);
    log('打开存档场景');
  }

  // ---- switches / variables ------------------------------------
  function names(kind) {
    var sys = window.$dataSystem;
    if (!sys) return null;
    return (kind === 'switch') ? sys.switches : sys.variables;
  }
  function renderList() {
    if (!listEl) return;
    listEl.innerHTML = '';
    if (tab === 'main') { renderMain(); return; }
    var kind = tab; // 'switch' | 'variable'
    var arr = names(kind);
    var store = (kind === 'switch') ? window.$gameSwitches
                                    : window.$gameVariables;
    if (!arr || !store) {
      listEl.appendChild(el('div', 'padding:10px;color:#ccc;',
        '引擎数据未就绪（先进游戏再开作弊菜单）'));
      return;
    }
    var shown = 0, matched = 0;
    for (var i = 1; i < arr.length && shown < 200; i++) {
      var name = arr[i] || '';
      if (searchText &&
          name.toLowerCase().indexOf(searchText) < 0 &&
          String(i) !== searchText) continue;
      matched++;
      shown++;
      (function(id, label) {
        var row = el('div',
          'display:flex;align-items:center;gap:8px;padding:4px 2px;' +
          'border-bottom:1px solid rgba(255,255,255,0.12);');
        var text = el('div',
          'flex:1;font-size:14px;color:#fff;word-break:break-all;',
          id + ' ' + (label || '(无名)'));
        row.appendChild(text);
        if (kind === 'switch') {
          var on = !!store.value(id);
          row.appendChild(button(on ? '开' : '关', function() {
            store.setValue(id, !store.value(id));
            say('开关 ' + id + ' ' + (label || '') + ' = ' +
                (store.value(id) ? '开' : '关'));
            renderList();
          }, on));
        } else {
          row.appendChild(el('div',
            'font-size:14px;color:#ffd93d;min-width:56px;text-align:right;',
            String(store.value(id))));
          row.appendChild(button('改', function() {
            selectedVar = { id: id, name: label };
            render();
          }));
        }
        listEl.appendChild(row);
      })(i, name);
    }
    if (matched >= 200) {
      listEl.appendChild(el('div', 'padding:8px;color:#aaa;font-size:13px;',
        '只显示前 200 条，用搜索缩小范围（可搜名字或编号）'));
    } else if (!matched) {
      listEl.appendChild(el('div', 'padding:10px;color:#ccc;',
        '没有匹配的' + (kind === 'switch' ? '开关' : '变量')));
    }
  }
  function renderMain() {
    var speed = window.__rmCheatSpeed || 1;
    var encOff = false;
    try {
      encOff = !!(window.$gameSystem &&
        $gameSystem.isEncounterEnabled &&
        !$gameSystem.isEncounterEnabled());
    } catch (e) {}
    [
      button('金钱 +10000', function() { gainGold(10000); }),
      button('金钱设为 999999', function() { setGold(999999); }),
      button('全队回复', recoverAll),
      button('全队升 1 级', function() { levelUp(false); }),
      button('全队满级', function() { levelUp(true); }),
      button('全部物品/武器/防具各 +1', gainAllItems),
      button('随时存档', openSave),
      button('无遇敌: ' + (encOff ? '开' : '关'), toggleEncounter, encOff)
    ].forEach(function(b) { listEl.appendChild(b); });
    var speedRow = el('div', 'margin-top:6px;');
    speedRow.appendChild(el('span',
      'color:#ccc;font-size:15px;margin:4px;', '倍速'));
    [1, 2, 3].forEach(function(n) {
      speedRow.appendChild(button(n + 'x',
        function() { setSpeed(n); }, speed === n));
    });
    listEl.appendChild(speedRow);
    listEl.appendChild(el('div',
      'padding:10px 4px;color:#aaa;font-size:13px;line-height:1.5;',
      '回想/CG 解锁：到「开关」页搜索 CG、回想、解锁等名字，把对应开关打开；' +
      '改完记得在游戏里存档。所有修改只改当前游戏状态。'));
  }
  function render() {
    if (!root) return;
    var panel = root.firstChild;
    panel.innerHTML = '';
    var head = el('div',
      'display:flex;align-items:center;gap:6px;margin-bottom:6px;');
    head.appendChild(el('div',
      'flex:1;font-size:18px;font-weight:bold;color:#fff;', '作弊菜单'));
    [['main', '常用'], ['switch', '开关'], ['variable', '变量']]
      .forEach(function(pair) {
        head.appendChild(button(pair[1], function() {
          tab = pair[0]; selectedVar = null; searchText = ''; render();
        }, tab === pair[0]));
      });
    head.appendChild(button('关闭', close));
    panel.appendChild(head);
    if (tab !== 'main') {
      var search = el('input',
        'width:100%;box-sizing:border-box;min-height:44px;padding:8px 10px;' +
        'margin:4px 0;border-radius:10px;border:1px solid rgba(255,255,255,0.35);' +
        'background:rgba(0,0,0,0.45);color:#fff;font-size:16px;');
      search.type = 'text';
      search.placeholder = tab === 'switch'
        ? '搜索开关名或编号（如 CG / 回想）' : '搜索变量名或编号';
      search.value = searchText;
      search.oninput = function() {
        searchText = String(search.value || '').trim().toLowerCase();
        renderList();
      };
      panel.appendChild(search);
      if (tab === 'variable' && selectedVar) {
        var editRow = el('div',
          'display:flex;align-items:center;gap:6px;margin:4px 0;');
        editRow.appendChild(el('div',
          'flex:1;color:#fff;font-size:14px;word-break:break-all;',
          '变量 ' + selectedVar.id + ' ' + (selectedVar.name || '')));
        var num = el('input',
          'width:120px;min-height:44px;padding:8px;border-radius:10px;' +
          'border:1px solid rgba(255,255,255,0.35);' +
          'background:rgba(0,0,0,0.45);color:#fff;font-size:16px;');
        num.type = 'number';
        num.setAttribute && num.setAttribute('inputmode', 'numeric');
        try { num.value = String($gameVariables.value(selectedVar.id)); }
        catch (e) { num.value = '0'; }
        editRow.appendChild(num);
        editRow.appendChild(button('确定', function() {
          var v = Number(num.value);
          if (!isFinite(v)) { say('变量: 请输入数字'); return; }
          $gameVariables.setValue(selectedVar.id, v);
          say('变量 ' + selectedVar.id + ' ' +
              (selectedVar.name || '') + ' = ' + v);
          renderList();
        }));
        panel.appendChild(editRow);
      }
    }
    listEl = el('div', 'overflow-y:auto;-webkit-overflow-scrolling:touch;' +
      'touch-action:pan-y;flex:1;min-height:0;');
    panel.appendChild(listEl);
    resultEl = el('div',
      'padding:8px 4px 2px;color:#7cfc00;font-size:14px;min-height:20px;',
      resultEl ? resultEl.textContent : '');
    panel.appendChild(resultEl);
    renderList();
  }
  function close() {
    if (root && root.parentNode) root.parentNode.removeChild(root);
    root = null; listEl = null; resultEl = null;
    log('作弊菜单关闭');
  }
  window.__rmCloseCheatMenu = close;
  window.__rmOpenCheatMenu = function() {
    try {
      if (root) { close(); return; }
      tab = 'main'; searchText = ''; selectedVar = null;
      root = el('div',
        'position:fixed;left:0;top:0;right:0;bottom:0;' +
        'z-index:2147483645;background:rgba(0,0,0,0.45);' +
        'display:flex;align-items:center;justify-content:center;' +
        'padding:calc(env(safe-area-inset-top, 0px) + 8px) ' +
        'calc(env(safe-area-inset-right, 0px) + 8px) ' +
        'calc(env(safe-area-inset-bottom, 0px) + 8px) ' +
        'calc(env(safe-area-inset-left, 0px) + 8px);' +
        'box-sizing:border-box;touch-action:auto;');
      var panel = el('div',
        'display:flex;flex-direction:column;width:100%;max-width:760px;' +
        'max-height:100%;box-sizing:border-box;padding:12px;' +
        'border-radius:16px;background:rgba(18,18,24,0.94);' +
        'border:1px solid rgba(255,255,255,0.25);' +
        'font-family:-apple-system,sans-serif;');
      root.appendChild(panel);
      // Keep touches inside the overlay: the shell bootstrap
      // preventDefaults document touchmove for the game canvas.
      ['touchstart', 'touchmove', 'touchend'].forEach(function(t) {
        root.addEventListener(t, function(ev) {
          if (ev.stopPropagation) ev.stopPropagation();
        }, { passive: true });
      });
      (document.body || document.documentElement).appendChild(root);
      render();
      log('作弊菜单打开');
    } catch (e) {
      log('作弊菜单打开失败: ' + e, 'error');
    }
  };
})();
"""#
}
