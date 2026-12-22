// BLUESECC Code: Monaco (the editor inside VS Code) in a plain window themed like the Tor shell.
// Swift owns the tabs and the files; this page holds one Monaco model per tab.
//   Swift → page : BC.open(id, path, base64Text, isNew) · BC.activate(id) · BC.close(id)
//                  BC.saved(id, version) · BC.requestSave(id) · BC.text(id) · BC.focus()
//   page → Swift : window.webkit.messageHandlers.bluesecc.postMessage({type, …})
(function () {
  'use strict';

  const post = (msg) => {
    try { window.webkit.messageHandlers.bluesecc.postMessage(msg); } catch (_) { /* not inside the app */ }
  };
  window.addEventListener('error', (e) => post({ type: 'log', text: `${e.message} (${e.filename}:${e.lineno})` }));
  window.addEventListener('unhandledrejection', (e) => post({ type: 'log', text: `unhandled: ${e.reason}` }));
  document.addEventListener('securitypolicyviolation', (e) => post({ type: 'log', text: `blocked by CSP: ${e.blockedURI}` }));

  const tabs = new Map();        // id → { model, viewState, savedVersion, path }
  let editor = null;
  let activeId = null;
  let ready = false;
  const queue = [];              // calls that arrived before Monaco finished loading

  // ---- theme: same navy / cyan palette as the Tor shell --------------------------------
  const BG = '#071127';          // navy of the window glass behind the page
  function defineTheme() {
    monaco.editor.defineTheme('bluesecc', {
      base: 'vs-dark',
      inherit: true,
      rules: [
        { token: '', foreground: 'E2E8F0' },
        { token: 'comment', foreground: '6A84A8', fontStyle: 'italic' },
        { token: 'keyword', foreground: '38BDF8' },
        { token: 'keyword.flow', foreground: 'C084FC' },
        { token: 'keyword.control', foreground: 'C084FC' },
        { token: 'string', foreground: '86EFAC' },
        { token: 'string.escape', foreground: 'FDE68A' },
        { token: 'number', foreground: 'FDE68A' },
        { token: 'regexp', foreground: 'FCA5A5' },
        { token: 'type', foreground: '67E8F9' },
        { token: 'type.identifier', foreground: '67E8F9' },
        { token: 'identifier', foreground: 'E2E8F0' },
        { token: 'variable', foreground: 'BAE6FD' },
        { token: 'variable.predefined', foreground: 'F472B6' },
        { token: 'constant', foreground: 'F472B6' },
        { token: 'predefined', foreground: '7DD3FC' },
        { token: 'annotation', foreground: 'FBBF24' },
        { token: 'decorator', foreground: 'FBBF24' },
        { token: 'delimiter', foreground: '94A3B8' },
        { token: 'operator', foreground: '94A3B8' },
        { token: 'tag', foreground: '38BDF8' },
        { token: 'metatag', foreground: 'C084FC' },
        { token: 'metatag.content', foreground: '86EFAC' },
        { token: 'attribute.name', foreground: '93C5FD' },
        { token: 'attribute.value', foreground: '86EFAC' },
        { token: 'attribute.value.number', foreground: 'FDE68A' },
        { token: 'attribute.value.unit', foreground: 'FDE68A' },
        { token: 'delimiter.html', foreground: '7C8DB0' },
        { token: 'delimiter.xml', foreground: '7C8DB0' },
        { token: 'key', foreground: '93C5FD' },
        { token: 'string.key.json', foreground: '93C5FD' },
        { token: 'string.value.json', foreground: '86EFAC' },
        { token: 'invalid', foreground: 'F87171' },
      ],
      colors: {
        // see-through: the window's navy glass (SwiftUI) is the background, so the map shows a little
        'editor.background': '#00000000',
        'editor.foreground': '#E2E8F0',
        'editorGutter.background': '#00000000',
        'minimap.background': '#00000000',
        // unset, Monaco paints the overview ruler (right edge) with the opaque default token background
        'editorOverviewRuler.background': '#00000000',
        // sticky lines cover the code scrolling under them, so they keep a solid background
        'editorStickyScroll.background': '#08142B',
        'editorStickyScrollHover.background': '#0E1C3D',
        'editorStickyScroll.shadow': '#00000099',
        'editorLineNumber.foreground': '#56739C',
        'editorLineNumber.activeForeground': '#7DD3FC',
        'editorCursor.foreground': '#38BDF8',
        'editor.lineHighlightBackground': '#3C64C81C',
        'editor.lineHighlightBorder': '#00000000',
        'editor.selectionBackground': '#1D4ED870',
        'editor.inactiveSelectionBackground': '#1E3A5F80',
        'editor.selectionHighlightBackground': '#38BDF822',
        'editor.wordHighlightBackground': '#38BDF81E',
        'editor.wordHighlightStrongBackground': '#38BDF830',
        'editor.findMatchBackground': '#FBBF2455',
        'editor.findMatchHighlightBackground': '#FBBF2426',
        'editor.linkedEditingBackground': '#38BDF818',
        'editorBracketMatch.background': '#38BDF822',
        'editorBracketMatch.border': '#38BDF8AA',
        'editorBracketHighlight.foreground1': '#38BDF8',
        'editorBracketHighlight.foreground2': '#C084FC',
        'editorBracketHighlight.foreground3': '#FBBF24',
        'editorIndentGuide.background1': '#14264A',
        'editorIndentGuide.activeBackground1': '#2D5084',
        'editorWhitespace.foreground': '#1E3A5F',
        'editorRuler.foreground': '#14264A',
        'editorWidget.background': '#0B1733',
        'editorWidget.foreground': '#E2E8F0',
        'editorWidget.border': '#1E3A5F',
        'editorSuggestWidget.background': '#0B1733',
        'editorSuggestWidget.border': '#1E3A5F',
        'editorSuggestWidget.foreground': '#CBD5E1',
        'editorSuggestWidget.selectedBackground': '#12305A',
        'editorSuggestWidget.selectedForeground': '#F8FAFC',
        'editorSuggestWidget.highlightForeground': '#38BDF8',
        'editorSuggestWidget.focusHighlightForeground': '#7DD3FC',
        'editorHoverWidget.background': '#0B1733',
        'editorHoverWidget.border': '#1E3A5F',
        'list.hoverBackground': '#102446',
        'list.activeSelectionBackground': '#12305A',
        'list.focusOutline': '#38BDF8',
        'focusBorder': '#38BDF8',
        'input.background': BG,
        'input.border': '#1E3A5F',
        'input.foreground': '#E2E8F0',
        'inputOption.activeBorder': '#38BDF8',
        'scrollbar.shadow': '#00000000',
        'scrollbarSlider.background': '#38BDF822',
        'scrollbarSlider.hoverBackground': '#38BDF840',
        'scrollbarSlider.activeBackground': '#38BDF866',
        'minimapSlider.background': '#38BDF81A',
        'minimapSlider.hoverBackground': '#38BDF830',
        'editorOverviewRuler.border': '#00000000',
        'editorLink.activeForeground': '#7DD3FC',
        'editorError.foreground': '#F87171',
        'editorWarning.foreground': '#FBBF24',
        'menu.background': '#0B1733',
        'menu.foreground': '#E2E8F0',
        'menu.selectionBackground': '#12305A',
        'menu.border': '#1E3A5F',
      },
    });
  }

  // ---- HTML: close tags as you type, like VS Code ---------------------------------------
  const TAG_LANGS = new Set(['html', 'xml', 'php', 'handlebars', 'razor', 'vue']);
  const VOID = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param',
    'source', 'track', 'wbr', 'keygen', 'command', 'basefont', 'frame', 'isindex']);
  const RAW = new Set(['script', 'style', 'textarea', 'title']);
  const TAG_RE = /<(\/?)([A-Za-z][\w:.-]*)((?:\s+(?:[^\s"'<>\/=]+)(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*(\/?)>/g;
  const SCAN_LIMIT = 400000;     // characters before the cursor that are scanned for open tags

  const isHtmlFamily = (lang) => lang !== 'xml';

  // Text before the cursor with comments blanked out, so tags inside <!-- … --> are ignored.
  function textBefore(model, pos) {
    const end = model.getOffsetAt(pos);
    const start = Math.max(0, end - SCAN_LIMIT);
    let text = model.getValue().slice(start, end);
    text = text.replace(/<!--[\s\S]*?(-->|$)/g, (m) => ' '.repeat(m.length));
    return text;
  }

  // Inside <script>/<style>/<textarea>/<title> nothing but its own closing tag counts as markup.
  function openRawElement(text) {
    const re = /<(\/?)(script|style|textarea|title)\b[^>]*>/gi;
    let m, open = null;
    while ((m = re.exec(text))) open = m[1] ? null : m[2].toLowerCase();
    return open;
  }

  // Unclosed elements before the cursor, innermost last.
  function openStack(text, lang) {
    const stack = [];
    const html = isHtmlFamily(lang);
    TAG_RE.lastIndex = 0;
    let m;
    while ((m = TAG_RE.exec(text))) {
      const closing = m[1] === '/';
      const name = m[2];
      const key = html ? name.toLowerCase() : name;
      const selfClosed = m[4] === '/';
      if (closing) {
        for (let i = stack.length - 1; i >= 0; i--) {
          if (stack[i].key === key) { stack.length = i; break; }
        }
      } else if (!selfClosed && !(html && VOID.has(key))) {
        stack.push({ name, key });
        if (html && RAW.has(key)) {
          // skip to the end of this raw-text element
          const close = new RegExp(`</${key}\\s*>`, 'ig');
          close.lastIndex = TAG_RE.lastIndex;
          const c = close.exec(text);
          if (!c) break;
          stack.pop();
          TAG_RE.lastIndex = c.index + c[0].length;
        }
      }
    }
    return stack;
  }

  function autoCloseAfterTyping(model, typed, pos, version) {
    const lang = model.getLanguageId();
    if (!TAG_LANGS.has(lang)) return;
    const before = textBefore(model, pos);
    const after = model.getValueInRange({
      startLineNumber: pos.lineNumber, startColumn: pos.column,
      endLineNumber: pos.lineNumber, endColumn: model.getLineMaxColumn(pos.lineNumber),
    });
    const html = isHtmlFamily(lang);

    if (typed === '>') {
      // `<div class="x">` → `<div class="x">|</div>`
      const lt = before.lastIndexOf('<');
      if (lt < 0) return;
      const m = /^<([A-Za-z][\w:.-]*)((?:\s+(?:[^\s"'<>\/=]+)(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*>$/.exec(before.slice(lt));
      if (!m) return;
      const name = m[1];
      const key = html ? name.toLowerCase() : name;
      if (html && VOID.has(key)) return;
      if (html && openRawElement(before.slice(0, lt))) return;   // `a<b>` typed inside <script> is not a tag
      if (after.startsWith(`</${name}>`)) return;
      insertAt(model, pos, version, `</${name}>`, 0);
    } else if (typed === '/') {
      // `</` → `</div>` for the innermost element that is still open
      if (!before.endsWith('</')) return;
      const head = before.slice(0, -2);
      const raw = html ? openRawElement(head) : null;
      const target = raw || (openStack(head, lang).pop() || {}).name;
      if (!target) return;
      if (after.startsWith('>')) insertAt(model, pos, version, target, target.length + 1);
      else insertAt(model, pos, version, target + '>', target.length + 1);
    }
  }

  // Inserts `text` at `pos` once the typing edit has finished, then puts the cursor `move` characters on.
  function insertAt(model, pos, version, text, move) {
    setTimeout(() => {
      if (editor.getModel() !== model || model.getAlternativeVersionId() !== version) return;
      const col = pos.column + move;
      editor.pushUndoStop();          // ⌘Z takes back the inserted tag first, then the typing
      editor.executeEdits('bluesecc.autoCloseTag',
        [{ range: new monaco.Range(pos.lineNumber, pos.column, pos.lineNumber, pos.column), text }],
        [new monaco.Selection(pos.lineNumber, col, pos.lineNumber, col)]);
      editor.pushUndoStop();
    }, 0);
  }

  function setupAutoCloseTags() {
    editor.onDidChangeModelContent((e) => {
      if (e.isUndoing || e.isRedoing || e.isFlush || e.changes.length !== 1) return;
      const change = e.changes[0];
      if ((change.text !== '>' && change.text !== '/') || change.rangeLength !== 0) return;
      const model = editor.getModel();
      const sel = editor.getSelection();
      if (!model || !sel || !sel.isEmpty() || editor.getSelections().length !== 1) return;
      const pos = sel.getPosition();
      // the cursor must sit right after the character that was typed
      const r = change.range;
      if (pos.lineNumber !== r.startLineNumber || pos.column !== r.startColumn + 1) return;
      autoCloseAfterTyping(model, change.text, pos, model.getAlternativeVersionId());
    });
  }

  // ---- Python: keywords, built-ins and a few VS Code style snippets ----------------------
  function setupPython() {
    const K = monaco.languages.CompletionItemKind;
    const R = monaco.languages.CompletionItemInsertTextRule.InsertAsSnippet;
    const keywords = ['False', 'None', 'True', 'and', 'as', 'assert', 'async', 'await', 'break', 'class', 'continue',
      'def', 'del', 'elif', 'else', 'except', 'finally', 'for', 'from', 'global', 'if', 'import', 'in', 'is',
      'lambda', 'nonlocal', 'not', 'or', 'pass', 'raise', 'return', 'try', 'while', 'with', 'yield', 'match', 'case'];
    const builtins = ['abs', 'all', 'any', 'ascii', 'bin', 'bool', 'breakpoint', 'bytearray', 'bytes', 'callable',
      'chr', 'classmethod', 'compile', 'complex', 'delattr', 'dict', 'dir', 'divmod', 'enumerate', 'eval', 'exec',
      'filter', 'float', 'format', 'frozenset', 'getattr', 'globals', 'hasattr', 'hash', 'help', 'hex', 'id', 'input',
      'int', 'isinstance', 'issubclass', 'iter', 'len', 'list', 'locals', 'map', 'max', 'memoryview', 'min', 'next',
      'object', 'oct', 'open', 'ord', 'pow', 'print', 'property', 'range', 'repr', 'reversed', 'round', 'set',
      'setattr', 'slice', 'sorted', 'staticmethod', 'str', 'sum', 'super', 'tuple', 'type', 'vars', 'zip',
      'Exception', 'ValueError', 'KeyError', 'TypeError', 'IndexError', 'FileNotFoundError', 'KeyboardInterrupt'];
    const snippets = [
      ['def', 'def ${1:name}(${2:args}):\n\t${0:pass}', 'function definition'],
      ['class', 'class ${1:Name}:\n\tdef __init__(self${2:, args}):\n\t\t${0:pass}', 'class definition'],
      ['if', 'if ${1:condition}:\n\t${0:pass}', 'if statement'],
      ['for', 'for ${1:item} in ${2:items}:\n\t${0:pass}', 'for loop'],
      ['while', 'while ${1:condition}:\n\t${0:pass}', 'while loop'],
      ['try', 'try:\n\t${1:pass}\nexcept ${2:Exception} as ${3:e}:\n\t${0:raise}', 'try / except'],
      ['with', 'with ${1:open(path)} as ${2:f}:\n\t${0:pass}', 'with statement'],
      ['ifmain', 'if __name__ == "__main__":\n\t${0:main()}', 'if __name__ == "__main__"'],
    ];
    monaco.languages.registerCompletionItemProvider('python', {
      provideCompletionItems(model, position) {
        const word = model.getWordUntilPosition(position);
        const range = new monaco.Range(position.lineNumber, word.startColumn, position.lineNumber, word.endColumn);
        const items = [];
        for (const [label, body, doc] of snippets) {
          items.push({ label, kind: K.Snippet, insertText: body, insertTextRules: R, detail: doc, range, sortText: '0' + label });
        }
        for (const k of keywords) items.push({ label: k, kind: K.Keyword, insertText: k, range, sortText: '1' + k });
        for (const b of builtins) items.push({ label: b, kind: K.Function, insertText: b, range, sortText: '2' + b });
        return { suggestions: items };
      },
    });
  }

  // ---- tabs and the bridge to Swift --------------------------------------------------
  function decode(b64) {
    const bin = atob(b64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    return new TextDecoder('utf-8').decode(bytes);
  }

  function languageName(id) {
    const lang = monaco.languages.getLanguages().find((l) => l.id === id);
    return (lang && lang.aliases && lang.aliases[0]) || id;
  }

  function sendStatus() {
    if (!editor) return;
    const model = editor.getModel();
    const sel = editor.getSelection();
    if (!model || !sel) return;
    const opts = model.getOptions();
    post({
      type: 'status',
      id: activeId,
      line: sel.positionLineNumber,
      col: sel.positionColumn,
      selected: model.getValueLengthInRange(sel),
      language: languageName(model.getLanguageId()),
      tabSize: opts.tabSize,
      spaces: opts.insertSpaces,
      eol: model.getEOL() === '\r\n' ? 'CRLF' : 'LF',
    });
  }

  function sendDirty(id) {
    const t = tabs.get(id);
    if (t) post({ type: 'dirty', id, dirty: t.model.getAlternativeVersionId() !== t.savedVersion });
  }

  const BC = {
    open(id, path, b64, isNew) {
      if (!ready) { queue.push(['open', id, path, b64, isNew]); return; }
      if (tabs.has(id)) { BC.activate(id); return; }
      const uri = monaco.Uri.file(path);
      const existing = monaco.editor.getModel(uri);
      if (existing) existing.dispose();
      const model = monaco.editor.createModel(decode(b64), undefined, uri);
      const t = { model, viewState: null, savedVersion: model.getAlternativeVersionId(), path };
      tabs.set(id, t);
      model.onDidChangeContent(() => sendDirty(id));
      model.onDidChangeLanguage(() => { if (activeId === id) sendStatus(); });
      post({ type: 'opened', id, language: languageName(model.getLanguageId()) });
      BC.activate(id);
    },
    activate(id) {
      if (!ready) { queue.push(['activate', id]); return; }
      const t = tabs.get(id);
      if (!t) return;
      if (activeId && activeId !== id && tabs.has(activeId)) tabs.get(activeId).viewState = editor.saveViewState();
      activeId = id;
      editor.setModel(t.model);
      if (t.viewState) editor.restoreViewState(t.viewState);
      editor.focus();
      sendStatus();
    },
    close(id) {
      if (!ready) { queue.push(['close', id]); return; }
      const t = tabs.get(id);
      if (!t) return;
      tabs.delete(id);
      if (activeId === id) { activeId = null; editor.setModel(null); }
      t.model.dispose();
    },
    // Swift wrote `version` of the text to disk
    saved(id, version) {
      const t = tabs.get(id);
      if (!t) return;
      t.savedVersion = version;
      sendDirty(id);
    },
    requestSave(id) {
      const t = tabs.get(id ?? activeId);
      if (t) post({ type: 'save', id: id ?? activeId, text: t.model.getValue(), version: t.model.getAlternativeVersionId() });
    },
    text(id) {
      const t = tabs.get(id);
      return t ? { text: t.model.getValue(), version: t.model.getAlternativeVersionId() } : null;
    },
    focus() { if (editor) editor.focus(); },
    layout() { if (editor) editor.layout(); },
  };
  window.BC = BC;

  // ---- boot --------------------------------------------------------------------------
  require.config({ paths: { vs: 'vs' } });
  require(['vs/editor/editor.main'], function () {
    defineTheme();
    if (window.emmetMonaco) {
      try {
        // 'standard': Emmet reads tokens through Monaco's public API (its default uses internals)
        emmetMonaco.emmetHTML(monaco, ['html', 'php', 'handlebars', 'razor'], { tokenizer: 'standard' });
        emmetMonaco.emmetCSS(monaco, ['css', 'scss', 'less'], { tokenizer: 'standard' });
      } catch (err) { post({ type: 'log', text: `emmet: ${err}` }); }
    }
    setupPython();

    editor = monaco.editor.create(document.getElementById('editor'), {
      model: null,
      theme: 'bluesecc',
      automaticLayout: true,
      fontFamily: "ui-monospace, 'SF Mono', Menlo, monospace",
      fontSize: 13,
      lineHeight: 20,
      letterSpacing: 0.2,
      padding: { top: 10, bottom: 10 },
      minimap: { enabled: true, renderCharacters: false, showSlider: 'mouseover' },
      scrollbar: { verticalScrollbarSize: 10, horizontalScrollbarSize: 10, useShadows: false },
      smoothScrolling: true,
      cursorBlinking: 'smooth',
      cursorSmoothCaretAnimation: 'on',
      renderLineHighlight: 'all',
      bracketPairColorization: { enabled: true },
      guides: { bracketPairs: 'active', indentation: true },
      linkedEditing: true,
      stickyScroll: { enabled: true },
      fixedOverflowWidgets: true,
      suggest: { preview: true, showStatusBar: false },
      'semanticHighlighting.enabled': false,
    });

    // VS Code keys: ⌘S save, ⌘W close the tab (instead of the app window)
    editor.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyS, () => BC.requestSave(activeId));
    editor.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyW, () => post({ type: 'closeTab', id: activeId }));

    setupAutoCloseTags();
    editor.onDidChangeCursorSelection(sendStatus);
    editor.onDidChangeModelOptions(sendStatus);
    editor.onDidFocusEditorWidget(() => post({ type: 'focus' }));

    ready = true;
    for (const [fn, ...args] of queue.splice(0)) BC[fn](...args);
    post({ type: 'ready' });
  });
})();
